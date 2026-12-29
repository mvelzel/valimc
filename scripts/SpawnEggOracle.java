import com.google.gson.*;
import io.netty.buffer.Unpooled;
import java.nio.file.*;
import java.util.*;
import net.minecraft.SharedConstants;
import net.minecraft.core.*;
import net.minecraft.core.component.*;
import net.minecraft.core.registries.*;
import net.minecraft.data.registries.VanillaRegistries;
import net.minecraft.nbt.*;
import net.minecraft.network.RegistryFriendlyByteBuf;
import net.minecraft.network.chat.Component;
import net.minecraft.resources.*;
import net.minecraft.server.Bootstrap;
import net.minecraft.util.ProblemReporter;
import net.minecraft.world.damagesource.DamageSources;
import net.minecraft.world.entity.*;
import net.minecraft.world.item.*;
import net.minecraft.world.item.component.*;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.storage.*;
import net.minecraft.world.phys.*;

/**
 * Spawn eggs (VMC-043f). `cases OUT`: per egg its type (`eggs`); what a mob
 * of the type saves after an egg's entity data was loaded into it (`tags`:
 * the data given and the save after) and after an egg's components were
 * applied (`components`); where `EntityType.create` stands bodies in and on
 * varied blocks (`positions`); and the baby its egg makes of a mob
 * (`babies`: its save, or null where it has none).
 */
public class SpawnEggOracle {
  static RegistryAccess registries;
  static AnimalOracle.Farm level;

  static String hex(CompoundTag tag) {
    var buf = new RegistryFriendlyByteBuf(Unpooled.buffer(), registries);
    try {
      buf.writeNbt(tag); byte[] bytes = new byte[buf.readableBytes()]; buf.readBytes(bytes);
      return HexFormat.of().formatHex(bytes);
    } finally { buf.release(); }
  }

  static String hex(ItemStack stack) {
    var buf = new RegistryFriendlyByteBuf(Unpooled.buffer(), registries);
    try {
      ItemStack.OPTIONAL_STREAM_CODEC.encode(buf, stack); byte[] bytes = new byte[buf.readableBytes()]; buf.readBytes(bytes);
      return HexFormat.of().formatHex(bytes);
    } finally { buf.release(); }
  }

  static CompoundTag saved(Entity e) {
    var out = TagValueOutput.createWithContext(ProblemReporter.DISCARDING, registries);
    e.saveWithoutId(out);
    return out.buildResult();
  }

  static CompoundTag compound(Object... kv) {
    var tag = new CompoundTag();
    for (int i = 0; i < kv.length; i += 2) {
      var k = (String)kv[i]; var v = kv[i + 1];
      if (v instanceof Integer n) tag.putInt(k, n);
      else if (v instanceof String s) tag.putString(k, s);
      else if (v instanceof Double d) tag.putDouble(k, d);
      else if (v instanceof Boolean b) tag.putBoolean(k, b);
      else if (v instanceof Float f) tag.putFloat(k, f);
      else tag.put(k, (Tag)v);
    }
    return tag;
  }

  static IntArrayTag ints(int... v) { return new IntArrayTag(v); }

  static ListTag list(Tag... tags) { var l = new ListTag(); l.addAll(List.of(tags)); return l; }

  // Entity data for `type`: a fresh mob's save with every plain value
  // changed, and the keys a fresh mob does not save.
  static CompoundTag data(String type, CompoundTag fresh, int n) {
    var pick = new Random(n * 31L + type.hashCode());
    var tag = new CompoundTag();
    for (var key : fresh.keySet().stream().sorted().toList()) {
      if (Set.of("UUID", "Pos", "id", "Brain", "Rotation", "Motion", "Invulnerable", "OnGround", "fall_distance",
          "DeathTime", "HurtTime", "HurtByTimestamp", "attributes", "ConversionTime", "InWaterTime", "last_hurt_by_mob").contains(key)) continue;
      switch (fresh.get(key)) {
        case ByteTag b -> tag.putByte(key, (byte)(b.byteValue() == 0 ? 1 : 0));
        case ShortTag s -> tag.putShort(key, (short)(s.shortValue() + pick.nextInt(9)));
        case IntTag i -> tag.putInt(key, i.intValue() + pick.nextInt(9));
        case LongTag l -> tag.putLong(key, l.longValue() + pick.nextInt(9));
        default -> {}
      }
    }
    if (n == 0) return tag;
    tag.put("Motion", list(DoubleTag.valueOf(.25), DoubleTag.valueOf(-.5), DoubleTag.valueOf(.125)));
    tag.put("Rotation", list(FloatTag.valueOf(pick.nextInt(720) - 360), FloatTag.valueOf(pick.nextInt(90))));
    tag.put("CustomName", compound("text", "Named " + n, "color", "red"));
    tag.putFloat("Health", 1 + pick.nextInt(60));
    tag.put("attributes", list(
        compound("id", "minecraft:max_health", "base", 5.0 + pick.nextInt(40),
            "modifiers", list(compound("id", "valimc:more", "amount", .5, "operation", "add_multiplied_base"))),
        compound("id", "minecraft:movement_speed", "base", .125),
        // As a saved absorption effect's own modifier.
        compound("id", "minecraft:max_absorption", "base", 0.0,
            "modifiers", list(compound("id", "minecraft:effect.absorption", "amount", 4.0, "operation", "add_value")))));
    tag.put("active_effects", list(compound("id", "minecraft:speed", "duration", 100 + n, "amplifier", 1, "show_icon", true),
        compound("id", "minecraft:glowing", "duration", -1, "show_particles", false, "ambient", true),
        compound("id", "minecraft:absorption", "duration", 90)));
    tag.put("equipment", compound("head", compound("id", "minecraft:iron_helmet", "count", 1),
        "mainhand", compound("id", "minecraft:stick", "count", 3)));
    tag.put("drop_chances", compound("head", 2f, "mainhand", .5f));
    tag.putFloat("AbsorptionAmount", 2);
    tag.putInt("TicksFrozen", 5);
    var at = ints(3, 70, -9);
    switch (type.substring(10)) {
      case "turtle" -> { tag.put("home_pos", at); }
      case "phantom" -> { tag.put("anchor_pos", at); tag.putInt("size", 3 * n); }
      case "vex" -> { tag.put("bound_pos", at); tag.putInt("life_ticks", 77); }
      case "wandering_trader" -> tag.put("wander_target", at);
      case "slime", "magma_cube" -> tag.putInt("Size", 2 * n - 1);
      // VMC-043m6: a small one without a block, a lit big one.
      case "sulfur_cube" -> {
        tag.putInt("Size", n - 1); tag.putInt("pickup_timer", 7 * n); tag.putBoolean("from_bucket", n == 1);
        if (n == 2) { tag.putInt("fuse", 44);
          tag.put("equipment", compound("body", compound("id", "minecraft:tnt", "count", 1))); }
      }
      case "villager", "zombie_villager" -> tag.put("VillagerData",
          compound("type", "minecraft:snow", "profession", "minecraft:mason", "level", n));
      case "zombie", "husk", "drowned" -> tag.putInt("DrownedConversionTime", 40);
      case "skeleton" -> tag.putInt("StrayConversionTime", 40);
      case "pillager", "vindicator", "evoker", "witch", "ravager" -> tag.put("patrol_target", at);
      case "mooshroom" -> tag.putString("Type", n == 1 ? "brown" : "red");
      case "salmon" -> tag.putString("type", n == 1 ? "small" : "large");
      case "cow", "pig", "chicken" -> { tag.putString("variant", n == 1 ? "minecraft:cold" : "warm"); tag.putString("sound_variant", "minecraft:classic"); }
      case "cat" -> { tag.putString("variant", n == 1 ? "minecraft:siamese" : "persian"); tag.putString("sound_variant", "minecraft:royal"); tame(tag, n); }
      case "ocelot" -> tag.putBoolean("Trusting", n == 1);
      case "parrot" -> { tag.putInt("Variant", n == 1 ? 3 : 9); tame(tag, n); }
      case "fox" -> { tag.putString("Type", n == 1 ? "snow" : "red");
        tag.put("Trusted", n == 1 ? list(ints(5, 6, 7, 8)) : list(ints(5, 6, 7, 8), ints(1, 2, 3, 4))); }
      case "panda" -> { tag.putString("MainGene", n == 1 ? "weak" : "brown"); tag.putString("HiddenGene", n == 1 ? "weak" : "lazy"); }
      case "polar_bear" -> { tag.putLong("anger_end_time", 900); tag.put("angry_at", ints(5, 6, 7, 8)); }
      case "wolf" -> { tag.putString("variant", n == 1 ? "minecraft:ashen" : "rusty"); tag.putString("sound_variant", "minecraft:puglin");
        tag.putLong("anger_end_time", 900); tag.put("angry_at", ints(5, 6, 7, 8)); tame(tag, n); }
      case "horse", "donkey", "mule", "skeleton_horse", "zombie_horse", "llama", "trader_llama", "camel", "camel_husk" -> {
        if (n == 1) tag.put("Owner", ints(9, 8, 7, 6));
        if (type.contains("camel")) tag.putLong("LastPoseTick", n == 1 ? -400 : 90);
        if (type.endsWith("horse")) tag.putInt("Variant", n * 259); }
      case "nautilus" -> tame(tag, n);
      case "zombie_nautilus" -> { tag.putString("variant", n == 1 ? "minecraft:warm" : "temperate"); tame(tag, n); }
      case "bee" -> { tag.put("hive_pos", at); if (n == 1) tag.put("flower_pos", ints(-4, 66, 8));
        tag.putLong("anger_end_time", 900); tag.put("angry_at", ints(5, 6, 7, 8)); }
      default -> {}
    }
    if (fresh.contains("InLove")) { tag.putInt("InLove", 200); tag.put("LoveCause", ints(1, 2, 3, 4)); }
    if (fresh.contains("Age")) tag.putInt("Age", n == 1 ? -4000 : 300);
    return tag;
  }

  /** A tamable animal's owner, and whether it sits. */
  static void tame(CompoundTag tag, int n) {
    tag.putBoolean("Sitting", n == 1);
    if (n == 1) tag.put("Owner", ints(9, 8, 7, 6)); else tag.remove("Owner");
  }

  // A zombie as it is: the AI scenes' own never drowns, and saves nothing of it.
  static Mob mob(String type) {
    return type.equals("minecraft:zombie") ? new net.minecraft.world.entity.monster.zombie.Zombie(level) : MobAiOracle.mob(type, level);
  }

  static JsonObject row(String type, CompoundTag save) {
    var o = new JsonObject(); o.addProperty("type", type); o.addProperty("save", hex(save)); return o;
  }

  @SuppressWarnings({"unchecked", "rawtypes"})
  static <T> void put(ItemStack stack, DataComponentType type, Object value) { stack.set(type, value); }

  // Every component an entity of these types takes from its item.
  static final List<String> COMPONENTS = List.of("sheep/color", "shulker/color", "cat/collar", "cat/variant", "cat/sound_variant",
      "cow/variant", "cow/sound_variant", "pig/variant", "pig/sound_variant", "chicken/variant", "chicken/sound_variant",
      "rabbit/variant", "horse/variant", "llama/variant", "mooshroom/variant", "salmon/size", "axolotl/variant", "villager/variant",
      "zombie_nautilus/variant", "wolf/collar", "wolf/variant", "wolf/sound_variant", "parrot/variant", "fox/variant", "tropical_fish/pattern", "tropical_fish/base_color", "tropical_fish/pattern_color");

  static List<?> values(String component) {
    var name = component.substring(component.indexOf('/') + 1);
    return switch (component) {
      case "mooshroom/variant" -> List.of(net.minecraft.world.entity.animal.cow.MushroomCow.Variant.values());
      case "rabbit/variant" -> List.of(net.minecraft.world.entity.animal.rabbit.Rabbit.Variant.values());
      case "horse/variant" -> List.of(net.minecraft.world.entity.animal.equine.Variant.values());
      case "llama/variant" -> List.of(net.minecraft.world.entity.animal.equine.Llama.Variant.values());
      case "salmon/size" -> List.of(net.minecraft.world.entity.animal.fish.Salmon.Variant.values());
      case "parrot/variant" -> List.of(net.minecraft.world.entity.animal.parrot.Parrot.Variant.values());
      case "fox/variant" -> List.of(net.minecraft.world.entity.animal.fox.Fox.Variant.values());
      case "axolotl/variant" -> List.of(net.minecraft.world.entity.animal.axolotl.Axolotl.Variant.values());
      case "tropical_fish/pattern" -> List.of(net.minecraft.world.entity.animal.fish.TropicalFish.Pattern.values());
      case "villager/variant" -> holders(Registries.VILLAGER_TYPE);
      case "cat/variant" -> holders(Registries.CAT_VARIANT);
      case "cat/sound_variant" -> holders(Registries.CAT_SOUND_VARIANT);
      case "wolf/variant" -> holders(Registries.WOLF_VARIANT);
      case "zombie_nautilus/variant" -> holders(Registries.ZOMBIE_NAUTILUS_VARIANT);
      case "wolf/sound_variant" -> holders(Registries.WOLF_SOUND_VARIANT);
      case "cow/variant" -> holders(Registries.COW_VARIANT);
      case "cow/sound_variant" -> holders(Registries.COW_SOUND_VARIANT);
      case "pig/variant" -> holders(Registries.PIG_VARIANT);
      case "pig/sound_variant" -> holders(Registries.PIG_SOUND_VARIANT);
      case "chicken/variant" -> holders(Registries.CHICKEN_VARIANT);
      case "chicken/sound_variant" -> holders(Registries.CHICKEN_SOUND_VARIANT);
      default -> List.of(DyeColor.values());
    };
  }

  @SuppressWarnings({"unchecked", "rawtypes"})
  static List<?> holders(ResourceKey key) {
    return ((Registry<?>)registries.lookupOrThrow(key)).listElements().sorted(Comparator.comparing(h -> ((Holder.Reference<?>)h).key().identifier().toString())).toList();
  }

  static JsonObject cases() throws Exception {
    var out = new JsonObject();
    var eggs = new JsonObject(); var tags = new JsonArray(); var babies = new JsonArray();
    var types = new ArrayList<String>();
    for (var item : BuiltInRegistries.ITEM) if (item instanceof SpawnEggItem) {
      var type = BuiltInRegistries.ENTITY_TYPE.getKey(net.minecraft.world.item.component.TypedEntityData.getType(new ItemStack(item))).toString();
      eggs.addProperty(BuiltInRegistries.ITEM.getKey(item).toString(), type); types.add(type);
    }
    Collections.sort(types);
    out.add("eggs", eggs);
    var skipped = new JsonArray();
    for (var type : types) {
      try {
        var fresh = saved(mob(type));
        for (int n = 0; n < 3; n++) {
          var m = mob(type); var data = data(type, fresh, n);
          TypedEntityData.of((EntityType)m.getType(), data).loadInto(m);
          var o = row(type, saved(m)); o.addProperty("data", hex(data)); tags.add(o);
        }
      } catch (Throwable e) { System.out.println(type + ": " + e); skipped.add(type); }
    }
    out.add("tags", tags); out.add("skipped", skipped);
    var components = new JsonArray();
    for (var name : COMPONENTS) {
      var type = "minecraft:" + name.substring(0, name.indexOf('/'));
      var component = BuiltInRegistries.DATA_COMPONENT_TYPE.getValue(Identifier.withDefaultNamespace(name));
      for (var value : values(name)) {
        var egg = new ItemStack(BuiltInRegistries.ITEM.getValue(Identifier.parse(type + "_spawn_egg")));
        put(egg, component, value);
        egg.set(DataComponents.CUSTOM_NAME, Component.literal("An egg's"));
        egg.set(DataComponents.CUSTOM_DATA, CustomData.of(compound("mine", 3)));
        var m = mob(type); m.applyComponentsFromItemStack(egg);
        var o = row(type, saved(m)); o.addProperty("egg", hex(egg)); components.add(o);
      }
    }
    out.add("components", components);
    out.add("positions", positions());
    for (var type : types) {
      var egg = new ItemStack(BuiltInRegistries.ITEM.getValue(Identifier.parse(type + "_spawn_egg")));
      egg.set(DataComponents.CUSTOM_NAME, Component.literal("Small"));
      for (int age : new int[]{0, -1200}) try {
        level.added = new ArrayList<>(); level.entities.clear();
        var parent = mob(type); parent.snapTo(4.25, 64, 2.75, 30, 10); if (age < 0) parent.setBaby(true);
        level.getRandom().setSeed(99);
        parent.getRandom().setSeed(5);
        var player = new BucketMobOracle.BucketPlayer(false);
        var baby = SpawnEggItem.spawnOffspringFromSpawnEgg(player, parent, (EntityType<? extends Mob>)parent.getType(), level, parent.position(), egg.copyWithCount(2));
        var o = new JsonObject(); o.addProperty("type", type); o.addProperty("parent_baby", parent.isBaby());
        o.add("save", baby.isPresent() ? new JsonPrimitive(hex(saved(baby.get()))) : JsonNull.INSTANCE);
        babies.add(o);
      } catch (Throwable e) { System.out.println("baby " + type + ": " + e); }
    }
    out.add("babies", babies);
    return out;
  }

  static JsonArray positions() throws Exception {
    var out = new JsonArray(); var at = new BlockPos(0, 64, 0);
    var states = new ArrayList<net.minecraft.world.level.block.state.BlockState>();
    for (var b : List.of(Blocks.AIR, Blocks.STONE, Blocks.WATER, Blocks.OAK_SLAB, Blocks.OAK_STAIRS, Blocks.OAK_FENCE, Blocks.OAK_TRAPDOOR,
        Blocks.CHEST, Blocks.SOUL_SAND, Blocks.HOPPER, Blocks.CAULDRON, Blocks.TALL_GRASS, Blocks.BAMBOO, Blocks.SCAFFOLDING, Blocks.POWDER_SNOW))
      states.add(b.defaultBlockState());
    states.add(Blocks.OAK_SLAB.defaultBlockState().setValue(SlabBlock.TYPE, net.minecraft.world.level.block.state.properties.SlabType.TOP));
    states.add(Blocks.SNOW.defaultBlockState().setValue(SnowLayerBlock.LAYERS, 4));
    var create = EntityType.class.getDeclaredMethod("getYOffset", net.minecraft.world.level.LevelReader.class, BlockPos.class, boolean.class, AABB.class);
    create.setAccessible(true);
    for (var type : List.of("minecraft:chicken", "minecraft:cow", "minecraft:slime", "minecraft:ghast", "minecraft:enderman"))
      for (var in : states) for (var below : states) for (boolean up : new boolean[]{false, true}) {
        level.blocks.clear(); level.blocks.put(at, in); level.blocks.put(at.below(), below);
        var m = mob(type); m.setPos(.5, 65, .5);
        var row = new JsonArray(); row.add(type); row.add(Block.getId(in)); row.add(Block.getId(below)); row.add(up);
        row.add((Double)create.invoke(null, level, at, up, m.getBoundingBox())); out.add(row);
      }
    level.blocks.clear();
    return out;
  }

  @SuppressWarnings({"unchecked", "rawtypes"})
  public static void main(String[] args) throws Exception {
    SharedConstants.tryDetectVersion(); Bootstrap.bootStrap();
    var lookup = VanillaRegistries.createWorldLookup();
    BuiltInRegistries.DATA_COMPONENT_INITIALIZERS.build(lookup).forEach(p -> p.apply());
    MobAiOracle.unsafe = (sun.misc.Unsafe)MobAiOracle.field(sun.misc.Unsafe.class, "theUnsafe").get(null);
    var all = new ArrayList<Registry<?>>();
    var damage = MobAiOracle.registry(Registries.DAMAGE_TYPE, lookup); all.add(damage);
    for (var key : List.of(Registries.ENCHANTMENT, Registries.PIG_VARIANT, Registries.PIG_SOUND_VARIANT, Registries.COW_VARIANT,
        Registries.COW_SOUND_VARIANT, Registries.CHICKEN_VARIANT, Registries.CHICKEN_SOUND_VARIANT, Registries.CAT_VARIANT,
        Registries.CAT_SOUND_VARIANT, Registries.WOLF_VARIANT, Registries.WOLF_SOUND_VARIANT, Registries.FROG_VARIANT,
        Registries.ZOMBIE_NAUTILUS_VARIANT))
      all.add(MobAiOracle.registry((ResourceKey)key, lookup));
    BuiltInRegistries.REGISTRY.forEach(all::add);
    try (var resources = new net.minecraft.server.packs.resources.MultiPackResourceManager(net.minecraft.server.packs.PackType.SERVER_DATA,
        List.of(net.minecraft.server.packs.repository.ServerPacksSource.createVanillaPackSource().fullResources()))) {
      for (var r : List.of(BuiltInRegistries.BLOCK, BuiltInRegistries.FLUID, BuiltInRegistries.ENTITY_TYPE, BuiltInRegistries.ITEM, damage))
        MobAiOracle.bind(resources, (Registry)r);
    }
    registries = new RegistryAccess.ImmutableRegistryAccess(all).freeze();
    BucketMobOracle.registries = registries;
    level = MobAiOracle.probe(AnimalOracle.Farm.class, lookup, registries, null);
    // Whom a wolf is angry at is looked for in every level.
    MobAiOracle.setFinal(net.minecraft.server.MinecraftServer.class, "levels", level.server, new java.util.HashMap<>());
    level.sources = new DamageSources(registries);
    BucketMobOracle.level = level;
    level.recipes = new net.minecraft.world.item.crafting.RecipeManager(AnimalOracle.reloadable());
    level.biomes = MobAiOracle.registry(Registries.BIOME, lookup);
    level.biome = level.biomes.getOrThrow(net.minecraft.world.level.biome.Biomes.PLAINS);
    var out = cases();
    Files.writeString(Path.of(args[1]), new GsonBuilder().disableHtmlEscaping().serializeNulls().create().toJson(out));
    System.out.println("PASS: " + out.getAsJsonArray("tags").size() + " entity data loads, " + out.getAsJsonArray("components").size()
        + " component eggs, " + out.getAsJsonArray("positions").size() + " positions, " + out.getAsJsonArray("babies").size() + " babies; skipped " + out.get("skipped"));
  }
}
