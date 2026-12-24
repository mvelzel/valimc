import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.SharedConstants;
import net.minecraft.core.*;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.core.registries.Registries;
import net.minecraft.data.registries.VanillaRegistries;
import net.minecraft.resources.Identifier;
import net.minecraft.resources.ResourceKey;
import net.minecraft.server.Bootstrap;
import net.minecraft.sounds.SoundEvent;
import net.minecraft.world.damagesource.DamageSources;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.animal.Animal;
import net.minecraft.world.item.ItemStack;
import net.minecraft.world.phys.Vec3;

/**
 * Farm animals (VMC-043c). `facts OUT` writes what the animals' modules read
 * of vanilla: per animal its baby dimensions and the items it eats
 * (`isFood`), the cow, pig and chicken variants with their spawn selectors
 * (priority and the biome tag each needs), their sound variants' sounds,
 * the types that are `Monster`s (a rabbit avoids them), the flowers a brown
 * mooshroom's stew takes effects from, and the protocol ids
 * of every sound the animals play. `cases OUT` ticks whole vanilla animals
 * as `MobAiOracle cases` does, with what happens to them between ticks
 * (falling in love, a baby fed): every tick each one's position, rotations,
 * random, running goals, age, love and own data, its sounds and entity
 * events, the blocks it ate and the children and orbs breeding added.
 * Lead scenes (VMC-043c3) tie animals to a player who walks or to a fence
 * knot: each tick adds the lead (holder, angular momentum, home, a stopped
 * `MOVE` flag), the holder's sounds, the entity links sent (a mob's
 * `link`) and the leads dropped as items. Wolves (VMC-043g) add their
 * owners, sitting, anger and armour, what their owners fight, the hits they
 * land on players, and hands and hits between ticks.
 */
public class AnimalOracle {
  static final List<String> ANIMALS = List.of("minecraft:cow", "minecraft:mooshroom", "minecraft:pig", "minecraft:sheep",
      "minecraft:chicken", "minecraft:rabbit", "minecraft:cat", "minecraft:wolf",
      // VMC-043e: turtles and axolotls (their own fixtures in MobAiOracle).
      "minecraft:turtle", "minecraft:axolotl",
      // VMC-043k: animals with brains (their cases in BrainAnimalOracle).
      "minecraft:armadillo", "minecraft:goat", "minecraft:frog", "minecraft:sniffer",
      // VMC-043h.
      "minecraft:ocelot", "minecraft:parrot",
      // VMC-043i.
      "minecraft:fox", "minecraft:panda", "minecraft:polar_bear",
      // VMC-046c1: horses and llamas.
      "minecraft:horse", "minecraft:donkey", "minecraft:mule", "minecraft:skeleton_horse",
      "minecraft:zombie_horse", "minecraft:llama", "minecraft:trader_llama",
      // VMC-046d2: camels.
      "minecraft:camel", "minecraft:camel_husk",
      // VMC-046d3: nautiluses.
      "minecraft:nautilus", "minecraft:zombie_nautilus",
      // VMC-046d4: happy ghasts.
      "minecraft:happy_ghast");
  // Animals with facts only: striders (VMC-043d, cases in NetherMobOracle) and
  // bees (VMC-043j1, cases in BeeOracle), hoglins (VMC-043n1, cases in PiglinOracle).
  static final List<String> FACTS_ONLY = List.of("minecraft:strider", "minecraft:bee", "minecraft:hoglin");
  // Sounds the animals play beyond their sound variants' and AI facts' own.
  static final List<String> SOUNDS = List.of("minecraft:entity.cow.milk", "minecraft:entity.mooshroom.milk",
      "minecraft:entity.mooshroom.suspicious_milk", "minecraft:entity.mooshroom.shear", "minecraft:entity.mooshroom.eat",
      "minecraft:entity.mooshroom.convert", "minecraft:entity.sheep.shear", "minecraft:entity.sheep.ambient",
      "minecraft:entity.sheep.hurt", "minecraft:entity.sheep.death", "minecraft:entity.chicken.egg",
      "minecraft:entity.rabbit.jump", "minecraft:entity.rabbit.attack", "minecraft:entity.rabbit.ambient",
      "minecraft:entity.rabbit.hurt", "minecraft:entity.rabbit.death", "minecraft:entity.mooshroom.milk",
      "minecraft:item.dye.use", "minecraft:entity.leash_knot.place", "minecraft:entity.leash_knot.break",
      "minecraft:item.lead.tied", "minecraft:item.lead.untied", "minecraft:item.lead.break", "minecraft:item.shears.snip",
      "minecraft:item.golden_dandelion.use", "minecraft:item.golden_dandelion.unuse",
      // VMC-043g: a wolf shaking dry, and its armour.
      "minecraft:entity.wolf.shake", "minecraft:item.wolf_armor.damage",
      "minecraft:item.wolf_armor.crack", "minecraft:item.wolf_armor.repair", "minecraft:item.wolf_armor.break",
      "minecraft:item.armor.unequip_wolf", "minecraft:item.armor.equip_wolf",
      // VMC-043h: a parrot's own.
      "minecraft:entity.parrot.ambient", "minecraft:entity.parrot.eat", "minecraft:entity.parrot.fly",
      "minecraft:entity.parrot.step",
      // VMC-043i: foxes', pandas' and polar bears' own.
      "minecraft:entity.fox.aggro", "minecraft:entity.fox.ambient", "minecraft:entity.fox.bite", "minecraft:entity.fox.eat",
      "minecraft:entity.fox.screech", "minecraft:entity.fox.sleep", "minecraft:entity.fox.sniff", "minecraft:entity.fox.spit",
      "minecraft:block.sweet_berry_bush.pick_berries",
      "minecraft:entity.panda.aggressive_ambient", "minecraft:entity.panda.ambient", "minecraft:entity.panda.bite",
      "minecraft:entity.panda.cant_breed", "minecraft:entity.panda.eat", "minecraft:entity.panda.pre_sneeze",
      "minecraft:entity.panda.sneeze", "minecraft:entity.panda.step", "minecraft:entity.panda.worried_ambient",
      "minecraft:entity.polar_bear.ambient", "minecraft:entity.polar_bear.ambient_baby", "minecraft:entity.polar_bear.step",
      "minecraft:entity.polar_bear.warning",
      // VMC-046d1.
      "minecraft:entity.strider.eat", "minecraft:entity.strider.step", "minecraft:entity.strider.step_lava");
  static final List<String> CATS = List.of("minecraft:all_black", "minecraft:calico", "minecraft:red", "minecraft:siamese", "minecraft:tabby");
  static final List<String> WOLVES = List.of("minecraft:ashen", "minecraft:black", "minecraft:chestnut", "minecraft:pale",
      "minecraft:rusty", "minecraft:snowy", "minecraft:spotted", "minecraft:striped", "minecraft:woods");
  static final List<ResourceKey<? extends Registry<?>>> VARIANTS = List.of(Registries.COW_VARIANT, Registries.PIG_VARIANT,
      Registries.CHICKEN_VARIANT, Registries.CAT_VARIANT, Registries.WOLF_VARIANT, Registries.FROG_VARIANT,
      // A drowned's zombie nautilus (VMC-043b2).
      Registries.ZOMBIE_NAUTILUS_VARIANT);

  // The types whose target goals, health and hits a trace shows too.
  static final Set<String> TRACKED = Set.of("minecraft:wolf", "minecraft:cat", "minecraft:ocelot", "minecraft:parrot",
      "minecraft:fox", "minecraft:panda", "minecraft:polar_bear", "minecraft:nautilus", "minecraft:zombie_nautilus", "minecraft:happy_ghast");

  static String bits(float f) { return Integer.toString(Float.floatToRawIntBits(f)); }

  static JsonArray dimensions(Entity e) {
    var a = new JsonArray();
    a.add(Float.floatToRawIntBits(e.getBbWidth())); a.add(Float.floatToRawIntBits(e.getBbHeight()));
    a.add(Float.floatToRawIntBits(e.getEyeHeight()));
    return a;
  }

  static String sound(Holder<SoundEvent> s, Set<String> used) {
    var name = s.value().location().toString();
    used.add(name);
    return name;
  }

  @SuppressWarnings({"unchecked", "rawtypes"})
  static JsonObject facts(HolderLookup.Provider lookup, MobAiOracle.Probe level, net.minecraft.server.packs.resources.ResourceManager resources) throws Exception {
    var out = new JsonObject(); out.addProperty("version", "26.3");
    out.addProperty("server_sha1", "33680f5f2ac32864d6d7cf5e56a705fdb3e05f4c");
    out.addProperty("spawn_group_baby_chance", Float.floatToRawIntBits(
        new net.minecraft.world.entity.AgeableMob.AgeableMobGroupData(true).getBabySpawnChance()));
    var water = new JsonObject();
    for (var name : List.of("minecraft:dolphin", "minecraft:squid", "minecraft:glow_squid")) {
      var mob = (AgeableMob)MobAiOracle.mob(name, level);
      var group = (AgeableMob.AgeableMobGroupData) mob.finalizeSpawn(level,
        level.getCurrentDifficultyAt(mob.blockPosition()), EntitySpawnReason.NATURAL, null);
      var row = new JsonObject();
      row.addProperty("baby_chance", Float.floatToRawIntBits(group.getBabySpawnChance()));
      mob.setBaby(true); row.add("baby", dimensions(mob)); water.add(name, row);
    }
    out.add("water_ageable", water);
    var used = new TreeSet<String>(SOUNDS);
    // Every sound of a horse, a llama, a camel, a nautilus or a happy ghast.
    for (var id : BuiltInRegistries.SOUND_EVENT.keySet())
      if (id.getPath().matches("entity\\.(horse|baby_horse|donkey|mule|skeleton_horse|zombie_horse|llama|camel|camel_husk|nautilus|baby_nautilus|zombie_nautilus|happy_ghast|ghastling)\\..*")) used.add(id.toString());
    var animals = new JsonObject();
    for (var name : java.util.stream.Stream.concat(ANIMALS.stream(), FACTS_ONLY.stream()).toList()) {
      var animal = (Animal)MobAiOracle.mob(name, level);
      var row = new JsonObject();
      row.add("adult", dimensions(animal));
      animal.setBaby(true);
      // A tame nautilus's; an untamed one eats what tames it (VMC-046d3).
      if (animal instanceof net.minecraft.world.entity.animal.nautilus.AbstractNautilus n) n.setTame(true, false);
      row.add("baby", dimensions(animal));
      var food = new JsonArray();
      BuiltInRegistries.ITEM.keySet().stream().sorted(Comparator.comparing(Identifier::toString)).forEach(id -> {
        if (animal.isFood(new ItemStack(BuiltInRegistries.ITEM.getValue(id)))) food.add(id.toString());
      });
      row.add("food", food);
      animals.add(name, row);
    }
    out.add("animals", animals);
    // The types a rabbit avoids as `Monster`s (`RabbitAvoidEntityGoal`'s class).
    var monsters = new JsonArray();
    BuiltInRegistries.ENTITY_TYPE.keySet().stream().sorted(Comparator.comparing(Identifier::toString)).forEach(id -> {
      var type = BuiltInRegistries.ENTITY_TYPE.getValue(id);
      if (type.getCategory() == MobCategory.MISC && type != EntityTypes.SHULKER) return;
      Entity e;
      try { e = type.create(level, EntitySpawnReason.COMMAND); } catch (RuntimeException ex) { return; }
      if (e instanceof net.minecraft.world.entity.monster.Monster) monsters.add(id.toString());
    });
    out.add("monsters", monsters);
    // What a brown mooshroom's stew gets from a flower it eats
    // (`SuspiciousEffectHolder`): its effects and durations.
    var flowers = new JsonObject();
    BuiltInRegistries.ITEM.keySet().stream().sorted(Comparator.comparing(Identifier::toString)).forEach(id -> {
      var holder = net.minecraft.world.level.block.SuspiciousEffectHolder.tryGet(BuiltInRegistries.ITEM.getValue(id));
      if (holder == null) return;
      var effects = new JsonArray();
      for (var e : holder.getSuspiciousEffects().effects()) {
        var a = new JsonArray(); a.add(e.effect().unwrapKey().orElseThrow().identifier().toString()); a.add(e.duration()); effects.add(a);
      }
      flowers.add(id.toString(), effects);
    });
    out.add("stew_flowers", flowers);
    // How likely a cat's gift is over the overworld's day
    // (`EnvironmentAttributes.CAT_WAKING_UP_GIFT_CHANCE`, 0 by default): its
    // track in the day timeline, which holds each keyframe until the next.
    try (var reader = resources.getResourceOrThrow(Identifier.parse("minecraft:timeline/day.json")).openAsReader()) {
      var day = JsonParser.parseReader(reader).getAsJsonObject();
      var track = day.getAsJsonObject("tracks").getAsJsonObject("minecraft:gameplay/cat_waking_up_gift_chance");
      if (!track.get("ease").getAsString().equals("constant") || !track.get("modifier").getAsString().equals("maximum"))
        throw new IllegalStateException("unexpected gift track " + track);
      var gift = new JsonObject(); gift.addProperty("period", day.get("period_ticks").getAsInt());
      gift.add("keyframes", track.get("keyframes"));
      out.add("cat_gift", gift);
      // When bees stay in their hives (`EnvironmentAttributes.BEES_STAY_IN_HIVE`,
      // false by default): its track, held the same way.
      var home = day.getAsJsonObject("tracks").getAsJsonObject("minecraft:gameplay/bees_stay_in_hive");
      if (home.has("ease") || !home.get("modifier").getAsString().equals("or"))
        throw new IllegalStateException("unexpected bee track " + home);
      var stay = new JsonObject(); stay.addProperty("period", day.get("period_ticks").getAsInt());
      stay.add("keyframes", home.get("keyframes"));
      out.add("bees_stay", stay);
    }
    var variants = new JsonObject();
    for (var key : VARIANTS) {
      var list = new JsonArray();
      var registry = lookup.lookupOrThrow((ResourceKey)key);
      registry.listElements().sorted(Comparator.comparing(h -> ((Holder.Reference)h).key().identifier().toString())).forEach(h -> {
        var holder = (Holder.Reference)h;
        var o = new JsonObject(); o.addProperty("name", holder.key().identifier().toString());
        var selectors = new JsonArray();
        for (var s : ((net.minecraft.world.entity.variant.PriorityProvider<?, ?>)holder.value()).selectors()) {
          var so = new JsonObject(); so.addProperty("priority", s.priority());
          if (s.condition().isEmpty()) so.add("biomes", JsonNull.INSTANCE);
          else if (s.condition().get() instanceof net.minecraft.world.entity.variant.BiomeCheck check)
            // A tag, or the biomes themselves (a wolf's, VMC-043g).
            so.add("biomes", check.requiredBiomes().unwrapKey()
                .<JsonElement>map(tag -> new JsonPrimitive(tag.location().toString()))
                .orElseGet(() -> {
                  var names = new JsonArray();
                  check.requiredBiomes().forEach(b -> names.add(b.unwrapKey().orElseThrow().identifier().toString()));
                  return names;
                }));
          // A cat's (VMC-044a3): inside a structure of a tag, or by the moon's brightness.
          else if (s.condition().get() instanceof net.minecraft.world.entity.variant.StructureCheck check)
            so.addProperty("structures", check.requiredStructures().unwrapKey().orElseThrow().location().toString());
          else if (s.condition().get() instanceof net.minecraft.world.entity.variant.MoonBrightnessCheck check) {
            var range = new JsonArray();
            range.add(check.range().min().map(v -> (com.google.gson.JsonElement)new com.google.gson.JsonPrimitive(v)).orElse(JsonNull.INSTANCE));
            range.add(check.range().max().map(v -> (com.google.gson.JsonElement)new com.google.gson.JsonPrimitive(v)).orElse(JsonNull.INSTANCE));
            so.add("moon", range);
          }
          else throw new IllegalStateException("unexpected spawn condition " + s.condition().get());
          selectors.add(so);
        }
        o.add("selectors", selectors);
        list.add(o);
      });
      variants.add(key.identifier().toString(), list);
    }
    out.add("variants", variants);
    // What a parrot makes of each mob it imitates (`MOB_SOUND_MAP`).
    var imitated = new TreeMap<String, String>();
    for (var e : ((Map<EntityType<?>, SoundEvent>)MobAiOracle.field(net.minecraft.world.entity.animal.parrot.Parrot.class, "MOB_SOUND_MAP").get(null)).entrySet()) {
      var name = e.getValue().location().toString(); used.add(name);
      imitated.put(BuiltInRegistries.ENTITY_TYPE.getKey(e.getKey()).toString(), name);
    }
    var parrot = new JsonObject(); imitated.forEach(parrot::addProperty);
    out.add("parrot_sounds", parrot);
    var soundVariants = new JsonObject();
    var cows = new JsonObject();
    lookup.lookupOrThrow(Registries.COW_SOUND_VARIANT).listElements()
        .sorted(Comparator.comparing(h -> h.key().identifier().toString())).forEach(h -> {
      var v = h.value(); var o = new JsonObject();
      o.addProperty("ambient", sound(v.ambientSound(), used)); o.addProperty("hurt", sound(v.hurtSound(), used));
      o.addProperty("death", sound(v.deathSound(), used)); o.addProperty("step", sound(v.stepSound(), used));
      cows.add(h.key().identifier().toString(), o);
    });
    soundVariants.add("minecraft:cow_sound_variant", cows);
    var pigs = new JsonObject();
    lookup.lookupOrThrow(Registries.PIG_SOUND_VARIANT).listElements()
        .sorted(Comparator.comparing(h -> h.key().identifier().toString())).forEach(h -> {
      var v = h.value();
      for (var set : List.of(Map.entry("adult", v.adultSounds()), Map.entry("baby", v.babySounds()))) {
        var s = set.getValue(); var o = new JsonObject();
        o.addProperty("ambient", sound(s.ambientSound(), used)); o.addProperty("hurt", sound(s.hurtSound(), used));
        o.addProperty("death", sound(s.deathSound(), used)); o.addProperty("step", sound(s.stepSound(), used));
        o.addProperty("eat", sound(s.eatSound(), used));
        var entry = pigs.has(h.key().identifier().toString()) ? pigs.getAsJsonObject(h.key().identifier().toString()) : new JsonObject();
        entry.add(set.getKey(), o); pigs.add(h.key().identifier().toString(), entry);
      }
    });
    soundVariants.add("minecraft:pig_sound_variant", pigs);
    var chickens = new JsonObject();
    lookup.lookupOrThrow(Registries.CHICKEN_SOUND_VARIANT).listElements()
        .sorted(Comparator.comparing(h -> h.key().identifier().toString())).forEach(h -> {
      var v = h.value();
      for (var set : List.of(Map.entry("adult", v.adultSounds()), Map.entry("baby", v.babySounds()))) {
        var s = set.getValue(); var o = new JsonObject();
        o.addProperty("ambient", sound(s.ambientSound(), used)); o.addProperty("hurt", sound(s.hurtSound(), used));
        o.addProperty("death", sound(s.deathSound(), used)); o.addProperty("step", sound(s.stepSound(), used));
        var entry = chickens.has(h.key().identifier().toString()) ? chickens.getAsJsonObject(h.key().identifier().toString()) : new JsonObject();
        entry.add(set.getKey(), o); chickens.add(h.key().identifier().toString(), entry);
      }
    });
    soundVariants.add("minecraft:chicken_sound_variant", chickens);
    // A cat's sound sets (VMC-044a3), adult and baby.
    var cats = new JsonObject();
    lookup.lookupOrThrow(Registries.CAT_SOUND_VARIANT).listElements()
        .sorted(Comparator.comparing(h -> h.key().identifier().toString())).forEach(h -> {
      var v = h.value(); var entry = new JsonObject();
      for (var set : List.of(Map.entry("adult", v.adultSounds()), Map.entry("baby", v.babySounds()))) {
        var c = set.getValue(); var o = new JsonObject();
        o.addProperty("ambient", sound(c.ambientSound(), used)); o.addProperty("stray_ambient", sound(c.strayAmbientSound(), used));
        o.addProperty("hiss", sound(c.hissSound(), used)); o.addProperty("hurt", sound(c.hurtSound(), used));
        o.addProperty("death", sound(c.deathSound(), used)); o.addProperty("eat", sound(c.eatSound(), used));
        o.addProperty("beg_for_food", sound(c.begForFoodSound(), used)); o.addProperty("purr", sound(c.purrSound(), used));
        o.addProperty("purreow", sound(c.purreowSound(), used));
        entry.add(set.getKey(), o);
      }
      cats.add(h.key().identifier().toString(), entry);
    });
    soundVariants.add("minecraft:cat_sound_variant", cats);
    // A wolf's sound sets (VMC-043g), adult and baby.
    var wolves = new JsonObject();
    lookup.lookupOrThrow(Registries.WOLF_SOUND_VARIANT).listElements()
        .sorted(Comparator.comparing(h -> h.key().identifier().toString())).forEach(h -> {
      var v = h.value(); var entry = new JsonObject();
      for (var set : List.of(Map.entry("adult", v.adultSounds()), Map.entry("baby", v.babySounds()))) {
        var c = set.getValue(); var o = new JsonObject();
        o.addProperty("ambient", sound(c.ambientSound(), used)); o.addProperty("death", sound(c.deathSound(), used));
        o.addProperty("growl", sound(c.growlSound(), used)); o.addProperty("hurt", sound(c.hurtSound(), used));
        o.addProperty("pant", sound(c.pantSound(), used)); o.addProperty("whine", sound(c.whineSound(), used));
        o.addProperty("step", sound(c.stepSound(), used));
        entry.add(set.getKey(), o);
      }
      wolves.add(h.key().identifier().toString(), entry);
    });
    soundVariants.add("minecraft:wolf_sound_variant", wolves);
    out.add("sound_variants", soundVariants);
    var sounds = new JsonObject();
    for (var n : used) sounds.addProperty(n, BuiltInRegistries.SOUND_EVENT.getId(BuiltInRegistries.SOUND_EVENT.getValue(Identifier.parse(n))));
    out.add("sounds", sounds);
    return out;
  }

  // ---- cases ----

  /** A probe level that records block edits, level and entity events, and entities added. */
  static class Farm extends MobAiOracle.Probe {
    List<JsonObject> edits; List<Entity> added;
    // The players as a brain's sensors list them (VMC-046d2), else none.
    List<net.minecraft.server.level.ServerPlayer> listed = List.of();
    // As they are now, while a scene acts (one that rides is no longer above, VMC-046d4).
    List<MobAiOracle.Fighter> acting = List.of();
    public List<net.minecraft.server.level.ServerPlayer> players() {
      try { for (int i = 0; i < acting.size(); i++) MobAiOracle.follow((MobAiOracle.ServerFighter)listed.get(i), acting.get(i)); }
      catch (Exception e) { throw new RuntimeException(e); }
      return listed.isEmpty() ? super.players() : listed;
    }
    // While a client's move is played: `doCheckFallDamage` asks for the chunks.
    boolean driving;
    public boolean hasChunksAt(int x0, int z0, int x1, int z1) { return driving || super.hasChunksAt(x0, z0, x1, z1); }
    public boolean setBlock(BlockPos p, net.minecraft.world.level.block.state.BlockState state, int flags, int limit) {
      var o = new JsonObject(); o.add("at", at(p)); o.addProperty("state", net.minecraft.world.level.block.Block.getId(state));
      edits.add(o); blocks.put(p.immutable(), state); return true;
    }
    public boolean destroyBlock(BlockPos p, boolean drop, Entity breaker, int limit) {
      var state = getBlockState(p);
      if (state.isAir()) return false;
      return setBlock(p, state.getFluidState().createLegacyBlock(), 3, limit);
    }
    public void levelEvent(Entity source, int type, BlockPos p, int data) {
      var o = new JsonObject(); o.add("at", at(p)); o.addProperty("event", type); o.addProperty("data", data); edits.add(o);
    }
    public void broadcastEntityEvent(Entity e, byte event) {
      var o = new JsonObject(); o.addProperty("event", event); sounds.computeIfAbsent(e, k -> new ArrayList<>()).add(o);
    }
    public boolean addFreshEntity(Entity e) {
      added.add(e);
      // We draw the partner's half of a panda cub's genes from the cub's
      // random (VMC-043i): its own random goes back that one draw.
      if (partner != null && e instanceof net.minecraft.world.entity.animal.panda.Panda) partner.run();
      return true;
    }
    Runnable partner;
    // A lamb's colour mixes its parents' dyes by vanilla's crafting recipes.
    net.minecraft.world.item.crafting.RecipeManager recipes;
    public net.minecraft.world.item.crafting.RecipeManager recipeAccess() { return recipes; }
    // Every block is one biome (plains in the traces); the biomes registry
    // has the data pack's tags bound (spawns' variants and colours read them).
    Holder<net.minecraft.world.level.biome.Biome> biome;
    Registry<net.minecraft.world.level.biome.Biome> biomes;
    HolderLookup.Provider lookup;
    /** A biome as the wolves' variants name it (themselves, not their tags), with its tags too. */
    @SuppressWarnings({"unchecked", "rawtypes"})
    Holder<net.minecraft.world.level.biome.Biome> named(String name) throws Exception {
      var key = ResourceKey.create(Registries.BIOME, Identifier.parse(name));
      var holder = lookup.lookupOrThrow(Registries.BIOME).getOrThrow(key);
      var bind = Holder.Reference.class.getDeclaredMethod("bindTags", Collection.class); bind.setAccessible(true);
      bind.invoke(holder, biomes.getOrThrow(key).tags().toList());
      return holder;
    }
    HolderLookup.RegistryLookup<net.minecraft.world.level.storage.loot.LootTable> tables;
    // The lookup the loot tables were read with (their variant predicates' holders).
    HolderLookup.Provider reloadable;
    public Holder<net.minecraft.world.level.biome.Biome> getBiome(BlockPos p) { return biome; }
    // An owner by its uuid.
    public net.minecraft.world.entity.player.Player getPlayerInAnyDimension(UUID uuid) {
      return getEntity(uuid) instanceof net.minecraft.world.entity.player.Player p ? p : null;
    }
    // A teleport needs its chunk (a cat with a gift, VMC-043h).
    public boolean hasChunk(int x, int z) { return true; }
    // Chests, some of them open (VMC-043h).
    Set<BlockPos> open = Set.of();
    // Day or a thunderstorm, and what lies about (VMC-043i).
    boolean day, storm;
    // No scene has rain, which heals a happy ghast sooner (VMC-046d4).
    public net.minecraft.world.level.biome.Biome.Precipitation precipitationAt(BlockPos p) { return net.minecraft.world.level.biome.Biome.Precipitation.NONE; }
    List<MobAiOracle.Drop> lying = List.of();
    public boolean isBrightOutside() { return day; }
    public boolean isThundering() { return storm; }
    // By day the light is the sky's alone.
    public float getLightLevelDependentMagicValue(BlockPos p) {
      return day && getBrightness(net.minecraft.world.level.LightLayer.SKY, p) == 15 ? 1.0F : 0.0F;
    }
    // No sky light within a full block (the ground a fox looks for shelter in).
    public int getBrightness(net.minecraft.world.level.LightLayer layer, BlockPos p) {
      return getBlockState(p).isSolidRender() ? 0 : super.getBrightness(layer, p);
    }
    public net.minecraft.world.level.block.entity.BlockEntity getBlockEntity(BlockPos p) {
      if (!getBlockState(p).is(net.minecraft.world.level.block.Blocks.CHEST)) return null;
      try {
        var chest = new net.minecraft.world.level.block.entity.ChestBlockEntity(p, getBlockState(p));
        var counter = MobAiOracle.field(net.minecraft.world.level.block.entity.ChestBlockEntity.class, "openersCounter").get(chest);
        MobAiOracle.field(net.minecraft.world.level.block.entity.ContainerOpenersCounter.class, "openCount").setInt(counter, open.contains(p) ? 1 : 0);
        return chest;
      } catch (Exception e) { throw new RuntimeException(e); }
    }
    // Leads find their holders by id.
    public Entity getEntity(int id) { for (var e : entities) if (e.getId() == id) return e; return null; }
  }

  /** Vanilla's reloadable registries (recipes, loot tables), loaded as the server loads them (`CraftingBulkOracle`'s way). */
  static HolderLookup.Provider reloadable() throws Exception {
    var initial = MiningToolOracle.initialize();
    try (var resources = new net.minecraft.server.packs.resources.MultiPackResourceManager(net.minecraft.server.packs.PackType.SERVER_DATA,
        List.of(net.minecraft.server.packs.repository.ServerPacksSource.createVanillaPackSource().fullResources()))) {
      var access = RegistryAccess.fromRegistryOfRegistries(BuiltInRegistries.REGISTRY);
      var pending = net.minecraft.tags.TagLoader.loadTagsForExistingRegistries(resources, access);
      var statics = net.minecraft.tags.TagLoader.buildUpdatedLookups(access, pending);
      var staticKeys = statics.stream().map(r -> r.key()).collect(java.util.stream.Collectors.toSet());
      var base = HolderLookup.Provider.create(java.util.stream.Stream.concat(initial.listRegistries().filter(r -> !staticKeys.contains(r.key())), statics.stream()));
      var loaded = net.minecraft.resources.RegistryDataLoader.load(resources, base.listRegistries().toList(),
          net.minecraft.resources.RegistryDataLoader.RELOADABLE_REGISTRIES, Runnable::run).join();
      var keys = loaded.listRegistryKeys().collect(java.util.stream.Collectors.toSet());
      var lookup = HolderLookup.Provider.create(java.util.stream.Stream.concat(base.listRegistries().filter(r -> !keys.contains(r.key())), loaded.listRegistries()));
      for (var tags : pending) tags.apply();
      return lookup;
    }
  }

  static JsonArray at(BlockPos p) { var a = new JsonArray(); a.add(p.getX()); a.add(p.getY()); a.add(p.getZ()); return a; }

  /** An animal placed: its type, where, its yaw, random seed, age and own data (`color`, `type`). */
  record Beast(String type, Vec3 position, float yaw, long seed, int age, Map<String, Object> data) {
    Beast(String type, Vec3 position, float yaw, long seed) { this(type, position, yaw, seed, 0, Map.of()); }
  }
  /**
   * At tick `tick`, something happens to mob `mob`: `love` (`setInLove`),
   * `feed` (a baby fed, `ageUp`), `hit` (player `player` hits it for
   * `amount`), `hand` (the player uses its main hand on it, or `bare` an empty one), `hurt_by` (it
   * hurt the player), `hurt` (the player hurt it), `ride` (the player's
   * empty hand, unless it rides already), `jump` (its client charged the
   * jump of what it rides), `off` (it gets off, left-handed at `amount` 1),
   * `use` (it uses `item`, sneaking at `amount` 1), `die` (what it wears
   * and carries falls, `dropEquipment`) or `strike` (mob `player` strikes it
   * for `amount`).
   * `sleep` and `wake` (after a night) are the player's own, in the bed it stands in.
   */
  record Act(int tick, int mob, String what, int player, float amount, String item) {
    Act(int tick, int mob, String what, int player, float amount) { this(tick, mob, what, player, amount, null); }
    Act(int tick, int mob, String what) { this(tick, mob, what, -1, 0); }
    Act(int tick, int mob, String what, int player) { this(tick, mob, what, player, 0); }
  }
  /** Mob `mob` on a lead held by player `player` (an index), by the knot on fence `knot` (`player` -1) or by mob `by`. */
  record Lead(int mob, int player, BlockPos knot, int by) {
    Lead(int mob, int player, BlockPos knot) { this(mob, player, knot, -1); }
  }
  /** From tick `from` to before `to`, player `player` moves by `step` each tick (its known movement). */
  record Walk(int player, int from, int to, Vec3 step) {}
  /**
   * At tick `tick`, the client of player `player` moves the mob it drives by
   * `step`, looking along `yaw` and `pitch` (`handleMoveVehicle` of a move
   * that is let through; what is not, `VehicleOracle` checks).
   */
  record Drive(int tick, int player, Vec3 step, float yaw, float pitch, boolean onGround) {}

  /**
   * A player who rides (VMC-046c2). One thrown off within a mob's tick is put
   * down after the tick, as ValiMC's sessions do it: until then it stays where
   * it sat and pushes nothing.
   */
  static class Rider extends MobAiOracle.Fighter {
    boolean ticking, opened; Vec3 down;
    Rider(net.minecraft.world.level.Level level, int n, net.minecraft.world.level.GameType mode) { super(level, n, mode); }
    public void dismountTo(double x, double y, double z) { if (ticking) down = new Vec3(x, y, z); else super.dismountTo(x, y, z); }
    public boolean isPushable() { return down == null && super.isPushable(); }
    public void openHorseInventory(net.minecraft.world.entity.animal.equine.AbstractHorse horse, net.minecraft.world.Container container) { opened = true; }
    public void openNautilusInventory(net.minecraft.world.entity.animal.nautilus.AbstractNautilus nautilus, net.minecraft.world.Container container) { opened = true; }
  }

  static void setup(Mob m, Beast b) throws Exception { setup(m, b, List.of()); }

  static void setup(Mob m, Beast b, List<? extends LivingEntity> players) throws Exception {
    if (m instanceof net.minecraft.world.entity.animal.equine.AbstractHorse h) { EquineOracle.setup(h, b.data); h.setAge(b.age); return; }
    if (m instanceof net.minecraft.world.entity.npc.wanderingtrader.WanderingTrader t) {
      t.setDespawnDelay((Integer)b.data.get("despawn_delay")); t.setNoAi(true); return;
    }
    // An owner first: what its taming changes comes before the rest.
    if (b.data.containsKey("owner")) {
      var tamable = (TamableAnimal)m;
      tamable.setOwner(players.get((Integer)b.data.get("owner")));
      tamable.setTame(true, true);
    }
    for (var e : b.data.entrySet()) switch (e.getKey()) {
      case "owner" -> {}
      // VMC-046d3: a nautilus's armour.
      case "worn" -> m.setItemSlot(EquipmentSlot.BODY, new ItemStack(BuiltInRegistries.ITEM.getValue(Identifier.parse((String)e.getValue()))));
      case "saddle" -> m.setItemSlot(EquipmentSlot.SADDLE, new ItemStack(net.minecraft.world.item.Items.SADDLE));
      // VMC-043i: whom a fox trusts, what one carries, a panda's genes.
      case "trusted" -> {
        var trust = net.minecraft.world.entity.animal.fox.Fox.class.getDeclaredMethod("addTrustedEntity", LivingEntity.class); trust.setAccessible(true);
        trust.invoke(m, players.get((Integer)e.getValue()));
      }
      case "fox" -> {
        var set = net.minecraft.world.entity.animal.fox.Fox.class.getDeclaredMethod("setVariant", net.minecraft.world.entity.animal.fox.Fox.Variant.class); set.setAccessible(true);
        set.invoke(m, net.minecraft.world.entity.animal.fox.Fox.Variant.valueOf(((String)e.getValue()).toUpperCase()));
      }
      case "holds" -> m.setItemSlot(EquipmentSlot.MAINHAND, new ItemStack(BuiltInRegistries.ITEM.getValue(Identifier.parse((String)e.getValue()))));
      case "stew" -> {
        var stew = new ItemStack(net.minecraft.world.item.Items.SUSPICIOUS_STEW);
        stew.set(net.minecraft.core.component.DataComponents.SUSPICIOUS_STEW_EFFECTS, new net.minecraft.world.item.component.SuspiciousStewEffects(List.of(
            new net.minecraft.world.item.component.SuspiciousStewEffects.Entry(net.minecraft.world.effect.MobEffects.SPEED, (Integer)e.getValue()),
            new net.minecraft.world.item.component.SuspiciousStewEffects.Entry(net.minecraft.world.effect.MobEffects.POISON, (Integer)e.getValue()))));
        m.setItemSlot(EquipmentSlot.MAINHAND, stew);
      }
      case "genes" -> {
        var genes = ((String)e.getValue()).split(",");
        ((net.minecraft.world.entity.animal.panda.Panda)m).setMainGene(net.minecraft.world.entity.animal.panda.Panda.Gene.valueOf(genes[0].toUpperCase()));
        ((net.minecraft.world.entity.animal.panda.Panda)m).setHiddenGene(net.minecraft.world.entity.animal.panda.Panda.Gene.valueOf(genes[1].toUpperCase()));
        ((net.minecraft.world.entity.animal.panda.Panda)m).setAttributes();
        m.setHealth(m.getMaxHealth());
      }
      case "on_back" -> ((net.minecraft.world.entity.animal.panda.Panda)m).setOnBack(true);
      case "sit" -> ((net.minecraft.world.entity.animal.panda.Panda)m).sit(true);
      case "in_love" -> ((Animal)m).setInLoveTime((Integer)e.getValue());
      case "ordered" -> { ((TamableAnimal)m).setOrderedToSit(true); ((TamableAnimal)m).setInSittingPose(true); }
      case "health" -> m.setHealth((Float)e.getValue());
      case "collar" -> {
        var set = m.getClass().getDeclaredMethod("setCollarColor", net.minecraft.world.item.DyeColor.class); set.setAccessible(true);
        set.invoke(m, net.minecraft.world.item.DyeColor.byId((Integer)e.getValue()));
      }
      case "variant" -> {
        var set = m.getClass().getDeclaredMethod("setVariant", Holder.class); set.setAccessible(true);
        set.invoke(m, m instanceof net.minecraft.world.entity.animal.feline.Cat ? variant((Farm)m.level(), Registries.CAT_VARIANT, (String)e.getValue())
            : m instanceof net.minecraft.world.entity.animal.nautilus.ZombieNautilus ? variant((Farm)m.level(), Registries.ZOMBIE_NAUTILUS_VARIANT, (String)e.getValue())
            : variant((Farm)m.level(), Registries.WOLF_VARIANT, (String)e.getValue()));
      }
      case "armor" -> {
        var armor = new ItemStack(net.minecraft.world.item.Items.WOLF_ARMOR);
        armor.setDamageValue((Integer)e.getValue());
        m.setItemSlot(EquipmentSlot.BODY, armor);
      }
      case "trusting" -> {
        var set = m.getClass().getDeclaredMethod("setTrusting", boolean.class); set.setAccessible(true); set.invoke(m, e.getValue());
      }
      case "parrot" -> {
        var set = m.getClass().getDeclaredMethod("setVariant", net.minecraft.world.entity.animal.parrot.Parrot.Variant.class); set.setAccessible(true);
        set.invoke(m, net.minecraft.world.entity.animal.parrot.Parrot.Variant.byId((Integer)e.getValue()));
      }
      case "color" -> ((net.minecraft.world.entity.animal.sheep.Sheep)m).setColor(net.minecraft.world.item.DyeColor.byId((Integer)e.getValue()));
      case "sheared" -> ((net.minecraft.world.entity.animal.sheep.Sheep)m).setSheared((Boolean)e.getValue());
      case "no_ai" -> m.setNoAi((Boolean)e.getValue());
      case "type" -> {
        if (m instanceof net.minecraft.world.entity.animal.rabbit.Rabbit r) {
          var set = r.getClass().getDeclaredMethod("setVariant", net.minecraft.world.entity.animal.rabbit.Rabbit.Variant.class); set.setAccessible(true);
          set.invoke(r, net.minecraft.world.entity.animal.rabbit.Rabbit.Variant.byId((Integer)e.getValue()));
        } else {
          var set = m.getClass().getDeclaredMethod("setVariant", net.minecraft.world.entity.animal.cow.MushroomCow.Variant.class); set.setAccessible(true);
          set.invoke(m, net.minecraft.world.entity.animal.cow.MushroomCow.Variant.valueOf(((String)e.getValue()).toUpperCase()));
        }
      }
      default -> throw new IllegalArgumentException(e.getKey());
    }
    if (m instanceof AgeableMob ageable) ageable.setAge(b.age);
    // What a fox hunts, which a spawn or a load sets by its variant.
    if (m instanceof net.minecraft.world.entity.animal.fox.Fox) {
      var hunts = net.minecraft.world.entity.animal.fox.Fox.class.getDeclaredMethod("setTargetGoals"); hunts.setAccessible(true); hunts.invoke(m);
    }
  }

  /** Whom a neutral mob is angry at: a player's number, or a mob's entity id. */
  static void angry(JsonObject o, Mob m) {
    var neutral = (net.minecraft.world.entity.NeutralMob)m;
    // A fresh polar bear's is 0, as good as the -1 of none.
    o.addProperty("anger_end", neutral.getPersistentAngerEndTime() == 0 ? -1 : neutral.getPersistentAngerEndTime());
    var at = neutral.getPersistentAngerTarget();
    o.addProperty("angry_at", at == null ? null : at.getUUID().getMostSignificantBits() == 1L ? at.getUUID().getLeastSignificantBits()
        : ((Farm)m.level()).getEntity(at.getUUID()).getId());
  }

  static void holds(JsonObject o, Mob m) {
    var held = m.getMainHandItem();
    o.addProperty("holds", held.isEmpty() ? null : BuiltInRegistries.ITEM.getKey(held.getItem()).toString());
  }

  /** A private flag of `m`'s own class. */
  static boolean is(Mob m, String name) {
    try { var get = m.getClass().getDeclaredMethod(name); get.setAccessible(true); return (Boolean)get.invoke(m); }
    catch (Exception e) { throw new RuntimeException(e); }
  }

  static void tamable(JsonObject o, TamableAnimal m) {
    o.addProperty("tame", m.isTame()); o.addProperty("sitting", m.isInSittingPose()); o.addProperty("ordered", m.isOrderedToSit());
    o.addProperty("owner", m.getOwnerReference() == null ? null : m.getOwnerReference().getUUID().getLeastSignificantBits());
  }

  /** What a trace shows of an animal's own data: age, love, and its type's. */
  static JsonObject data(Mob m) {
    var o = new JsonObject();
    if (m instanceof net.minecraft.world.entity.npc.wanderingtrader.WanderingTrader t) o.addProperty("despawn_delay", t.getDespawnDelay());
    // What only stands in a scene (a skeleton).
    if (!(m instanceof Animal a)) return o;
    o.addProperty("age", a.getAge()); o.addProperty("in_love", a.getInLoveTime());
    if (m instanceof net.minecraft.world.entity.animal.sheep.Sheep sh) {
      o.addProperty("color", sh.getColor().getId()); o.addProperty("sheared", sh.isSheared());
    }
    if (m instanceof net.minecraft.world.entity.animal.rabbit.Rabbit r) {
      o.addProperty("type", r.getVariant().id());
      try { o.addProperty("jumping", MobAiOracle.field(LivingEntity.class, "jumping").getBoolean(r)); }
      catch (Exception ex) { throw new RuntimeException(ex); }
    }
    if (m instanceof net.minecraft.world.entity.animal.cow.MushroomCow c) o.addProperty("type", c.getVariant().getSerializedName());
    if (m instanceof net.minecraft.world.entity.animal.chicken.Chicken c) o.addProperty("egg_time", c.eggTime);
    // A cat (VMC-044a3): its variant, collar, lying and relaxing, its
    // tamable flags, crouching and sprinting.
    if (m instanceof net.minecraft.world.entity.animal.feline.Cat c) {
      o.addProperty("variant", c.getVariant().unwrapKey().orElseThrow().identifier().toString());
      o.addProperty("collar", c.getCollarColor().getId()); o.addProperty("lying", c.isLying()); o.addProperty("relax", is(c, "isRelaxStateOne"));
      tamable(o, c);
      o.addProperty("crouching", c.getPose() == net.minecraft.world.entity.Pose.CROUCHING); o.addProperty("sprinting", c.isSprinting());
    }
    if (m instanceof net.minecraft.world.entity.animal.feline.Ocelot c) {
      o.addProperty("trusting", is(c, "isTrusting"));
      o.addProperty("crouching", c.getPose() == net.minecraft.world.entity.Pose.CROUCHING); o.addProperty("sprinting", c.isSprinting());
    }
    if (m instanceof net.minecraft.world.entity.animal.parrot.Parrot c) { o.addProperty("variant", c.getVariant().getId()); tamable(o, c); }
    // A wolf (VMC-043g): its variant, collar, tamable state and anger.
    if (m instanceof net.minecraft.world.entity.animal.wolf.Wolf w) {
      o.addProperty("variant", w.get(net.minecraft.core.component.DataComponents.WOLF_VARIANT).unwrapKey().orElseThrow().identifier().toString());
      o.addProperty("collar", w.getCollarColor().getId()); o.addProperty("interested", w.isInterested());
      tamable(o, w); angry(o, w);
      var armor = w.getBodyArmorItem();
      o.addProperty("armor", armor.isEmpty() ? null : armor.getDamageValue());
    }
    // VMC-043i: foxes, pandas and polar bears.
    if (m instanceof net.minecraft.world.entity.animal.fox.Fox c) {
      o.addProperty("variant", c.getVariant().getSerializedName());
      o.addProperty("sitting", is(c, "isSitting")); o.addProperty("crouching", is(c, "isCrouching"));
      o.addProperty("interested", is(c, "isInterested")); o.addProperty("pouncing", is(c, "isPouncing"));
      o.addProperty("asleep", is(c, "isSleeping")); o.addProperty("faceplanted", is(c, "isFaceplanted"));
      o.addProperty("defending", is(c, "isDefending"));
      try {
        var get = net.minecraft.world.entity.animal.fox.Fox.class.getDeclaredMethod("getTrustedEntities"); get.setAccessible(true);
        var trusted = new JsonArray();
        ((java.util.stream.Stream<?>)get.invoke(c)).forEach(r -> trusted.add(((net.minecraft.world.entity.EntityReference<?>)r).getUUID().getLeastSignificantBits()));
        o.add("trusted", trusted);
      } catch (ReflectiveOperationException ex) { throw new RuntimeException(ex); }
      holds(o, c);
      // What a stew it ate does to it, and the stew it holds.
      var effects = new JsonArray();
      c.getActiveEffects().stream().sorted(Comparator.comparingInt(e -> BuiltInRegistries.MOB_EFFECT.getId(e.getEffect().value()))).forEach(e -> {
        var row = new JsonArray(); row.add(BuiltInRegistries.MOB_EFFECT.getId(e.getEffect().value())); row.add(e.getDuration()); row.add(e.getAmplifier()); effects.add(row);
      });
      o.add("effects", effects);
      var stew = c.getMainHandItem().get(net.minecraft.core.component.DataComponents.SUSPICIOUS_STEW_EFFECTS);
      if (stew != null) {
        var flowers = new JsonArray();
        for (var e : stew.effects()) { var row = new JsonArray(); row.add(e.effect().unwrapKey().orElseThrow().identifier().toString()); row.add(e.duration()); flowers.add(row); }
        o.add("stew", flowers);
      }
    }
    if (m instanceof net.minecraft.world.entity.animal.panda.Panda c) {
      o.addProperty("main_gene", c.getMainGene().getSerializedName()); o.addProperty("hidden_gene", c.getHiddenGene().getSerializedName());
      o.addProperty("unhappy", c.getUnhappyCounter()); o.addProperty("sneezes", c.getSneezeCounter());
      try {
        var get = net.minecraft.world.entity.animal.panda.Panda.class.getDeclaredMethod("getEatCounter"); get.setAccessible(true); o.addProperty("eating", (Integer)get.invoke(c));
      } catch (ReflectiveOperationException ex) { throw new RuntimeException(ex); }
      o.addProperty("sneezing", c.isSneezing()); o.addProperty("rolling", c.isRolling());
      o.addProperty("sitting", c.isSitting()); o.addProperty("on_back", c.isOnBack());
      holds(o, c);
    }
    if (m instanceof net.minecraft.world.entity.animal.polarbear.PolarBear c) { o.addProperty("standing", c.isStanding()); angry(o, c); }
    if (m instanceof net.minecraft.world.entity.animal.equine.AbstractHorse h) EquineOracle.data(h, o);
    MountOracle.data(m, o);
    for (var name : List.of("variant")) {
      if (m instanceof net.minecraft.world.entity.animal.cow.Cow c) o.addProperty(name, c.getVariant().unwrapKey().orElseThrow().identifier().toString());
      if (m instanceof net.minecraft.world.entity.animal.frog.Frog c) o.addProperty(name, c.getVariant().unwrapKey().orElseThrow().identifier().toString());
      if (m instanceof net.minecraft.world.entity.animal.pig.Pig c) o.addProperty(name, c.getVariant().unwrapKey().orElseThrow().identifier().toString());
      if (m instanceof net.minecraft.world.entity.animal.chicken.Chicken c) o.addProperty(name, c.getVariant().unwrapKey().orElseThrow().identifier().toString());
    }
    return o;
  }

  /** A stack as a trace shows it: its item, count and damage. */
  static JsonElement held(ItemStack stack) {
    if (stack.isEmpty()) return JsonNull.INSTANCE;
    var a = new JsonArray(); a.add(BuiltInRegistries.ITEM.getKey(stack.getItem()).toString()); a.add(stack.getCount()); a.add(stack.getDamageValue());
    return a;
  }

  static long seedOf(java.lang.reflect.Field seed, Mob m) throws Exception {
    return ((java.util.concurrent.atomic.AtomicLong)seed.get(m.getRandom())).get();
  }

  static JsonObject run(Farm level, String name, List<MobAiOracle.Block> blocks, List<Beast> beasts, List<MobAiOracle.Stand> stands,
      List<Act> acts, int ticks) throws Exception {
    return run(level, name, blocks, beasts, stands, acts, List.of(), List.of(), ticks);
  }

  static JsonObject run(Farm level, String name, List<MobAiOracle.Block> blocks, List<Beast> beasts, List<MobAiOracle.Stand> stands,
      List<Act> acts, List<Lead> leads, List<Walk> walks, int ticks) throws Exception {
    return run(level, name, blocks, beasts, stands, acts, leads, walks, List.of(), ticks);
  }

  /** A lead that broke, which its holder sounds (a mob too, not only a player or a knot). */
  static boolean broke(JsonObject sound) {
    return sound.has("sound") && sound.get("sound").getAsString().equals("minecraft:item.lead.break");
  }

  /** What a trace shows of a mob's lead: its holder's id (-1: none), angular momentum, home and stopped `MOVE` flag. */
  static JsonObject leash(Mob m, java.lang.reflect.Field disabled) throws Exception {
    var o = new JsonObject();
    var data = m.getLeashData();
    o.addProperty("holder", data == null || data.leashHolder == null ? -1 : data.leashHolder.getId());
    o.addProperty("momentum", data == null ? null : MobAiOracle.bits(data.angularMomentum));
    if (m.hasHome()) { var h = at(m.getHomePosition()); h.add(m.getHomeRadius()); o.add("home", h); }
    var flags = (EnumSet<?>)disabled.get(MobAiOracle.field(Mob.class, "goalSelector").get(m));
    o.addProperty("move_off", flags.contains(net.minecraft.world.entity.ai.goal.Goal.Flag.MOVE));
    // Whether a happy ghast shows that it holds one on four leads (VMC-043n4).
    if (m instanceof net.minecraft.world.entity.animal.happyghast.HappyGhast g) o.addProperty("holds", g.isLeashHolder());
    return o;
  }

  static JsonObject run(Farm level, String name, List<MobAiOracle.Block> blocks, List<Beast> beasts, List<MobAiOracle.Stand> stands,
      List<Act> acts, List<Lead> leads, List<Walk> walks, List<Drive> drives, int ticks) throws Exception {
    level.blocks.clear(); level.entities.clear(); level.fighters.clear(); level.sounds.clear(); level.time = 1000L; level.ids = 0;
    level.edits = new ArrayList<>(); level.added = new ArrayList<>(); level.listed = List.of();
    var levelRandom = net.minecraft.util.RandomSource.create(7L);
    MobAiOracle.unsafe.putObject(level, MobAiOracle.unsafe.objectFieldOffset(net.minecraft.world.level.Level.class.getDeclaredField("random")), levelRandom);
    for (var b : blocks) level.blocks.put(new BlockPos(b.x(), b.y(), b.z()), b.state());
    var fighters = new ArrayList<MobAiOracle.Fighter>();
    int n = 0;
    for (var s : stands) {
      var mode = net.minecraft.world.level.GameType.byName(s.mode());
      var f = acts.stream().anyMatch(a -> List.of("ride", "use").contains(a.what)) ? new Rider(level, ++n, mode) : new MobAiOracle.Fighter(level, ++n, mode);
      f.snapTo(s.position().x, s.position().y, s.position().z, 0, 0);
      f.getAbilities().instabuild = s.mode().equals("creative");
      if (s.mainhand() != null) f.setItemSlot(EquipmentSlot.MAINHAND, new ItemStack(BuiltInRegistries.ITEM.getValue(Identifier.parse(s.mainhand())), 64));
      fighters.add(f); level.fighters.add(f); level.entities.add(f);
    }
    var seedField = MobAiOracle.field(net.minecraft.world.level.levelgen.LegacyRandomSource.class, "seed");
    var mobs = new ArrayList<Mob>();
    var placed = new JsonArray(); var gates = new JsonArray(); var sensors = new JsonArray();
    for (var b : beasts) {
      var m = MobAiOracle.mob(b.type, level);
      setup(m, b, fighters);
      m.getRandom().setSeed(b.seed);
      // One that thinks with a brain (VMC-046d2): its own randoms and first scans.
      MobAiOracle.seedBrain(m, b.seed, gates, sensors);
      m.setSilent(false);
      m.snapTo(b.position.x, b.position.y, b.position.z, b.yaw, 0);
      m.setYHeadRot(b.yaw); m.setYBodyRot(b.yaw);
      mobs.add(m); level.entities.add(m);
      var o = new JsonObject(); o.addProperty("type", b.type); o.add("position", MobAiOracle.bits(b.position));
      o.addProperty("yaw", Float.floatToRawIntBits(b.yaw)); o.addProperty("seed", b.seed); o.addProperty("id", m.getId());
      o.add("data", data(m)); o.addProperty("no_ai", m.isNoAi()); o.addProperty("health", m.getHealth()); placed.add(o);
    }
    level.partner = !(mobs.getLast() instanceof net.minecraft.world.entity.animal.panda.Panda) ? null : () -> {
      try {
        var state = (java.util.concurrent.atomic.AtomicLong)seedField.get(mobs.getLast().getRandom());
        state.set((state.get() - 0xBL) * 0xDFE05BCB1365L & (1L << 48) - 1);
      } catch (IllegalAccessException e) { throw new RuntimeException(e); }
    };
    // What lies about, its pickup delay over.
    for (var d : level.lying) {
      var item = new net.minecraft.world.entity.item.ItemEntity(level, d.position().x, d.position().y, d.position().z,
          new ItemStack(BuiltInRegistries.ITEM.getValue(Identifier.parse(d.item())), d.count()), 0, 0, 0);
      item.setPickUpDelay(0); level.entities.add(item);
    }
    var knots = new JsonArray();
    for (var lead : leads) {
      var m = mobs.get(lead.mob);
      if (lead.by >= 0) m.setLeashedTo(mobs.get(lead.by), false);
      else if (lead.player >= 0) m.setLeashedTo(fighters.get(lead.player), false);
      else {
        var knot = net.minecraft.world.entity.decoration.LeashFenceKnotEntity.getKnot(level, lead.knot).orElse(null);
        if (knot == null) {
          knot = new net.minecraft.world.entity.decoration.LeashFenceKnotEntity(level, lead.knot);
          level.entities.add(knot);
          var k = at(lead.knot); k.add(knot.getId()); knots.add(k);
        }
        m.setLeashedTo(knot, false);
      }
    }
    if (mobs.stream().anyMatch(MountOracle::thinks)) {
      level.listed = new ArrayList<>();
      for (var f : fighters) level.listed.add(MobAiOracle.serverFighter(f));
    }
    var disabled = MobAiOracle.field(net.minecraft.world.entity.ai.goal.GoalSelector.class, "disabledFlags");
    var goalSelector = MobAiOracle.field(Mob.class, "goalSelector");
    var targetSelector = MobAiOracle.field(Mob.class, "targetSelector");
    var push = LivingEntity.class.getDeclaredMethod("pushEntities"); push.setAccessible(true);
    var wade = Entity.class.getDeclaredMethod("updateFluidInteraction"); wade.setAccessible(true);
    var trace = new JsonArray();
    var born = new JsonArray();
    // A trap sprung, or one gone with the trader that led it (VMC-046c4), ends a scene.
    boolean sprung = false;
    // Rides (VMC-046c2): what was done of them, and each tick who sits where.
    var rides = acts.stream().anyMatch(a -> List.of("ride", "use").contains(a.what));
    var skipped = new HashSet<Act>();
    var driven = new JsonArray();
    var cooldown = MobAiOracle.field(Entity.class, "boardingCooldown");
    var lastSource = MobAiOracle.field(LivingEntity.class, "lastDamageSource");
    var lastStamp = MobAiOracle.field(LivingEntity.class, "lastDamageStamp");
    for (int t = 0; t < ticks; t++) {
      level.time++;
      // A player's own clock, which stamps its fights.
      for (var f : fighters) { f.tickCount = t + 1; f.hits.clear(); }
      var offs = new JsonArray(); var uses = new JsonArray();
      if (!level.listed.isEmpty()) level.acting = fighters;
      for (var act : acts) if (act.tick == t && act.what.equals("sleep")) {
        var f = fighters.get(act.player);
        var at = f.position();
        f.setPose(net.minecraft.world.entity.Pose.SLEEPING); f.setSleepingPos(BlockPos.containing(at)); f.setPos(at);
        MobAiOracle.field(net.minecraft.world.entity.player.Player.class, "sleepCounter").setInt(f, 100);
      } else if (act.tick == t && act.what.equals("wake")) {
        var f = fighters.get(act.player);
        f.setPose(net.minecraft.world.entity.Pose.STANDING); f.clearSleepingPos();
      } else if (act.tick == t) {
        if (act.what.equals("strike")) {
          mobs.get(act.mob).hurtServer(level, level.damageSources().mobAttack(mobs.get(act.player)), act.amount); continue;
        }
        var a = (Animal)mobs.get(act.mob);
        level.acted = a;
        var f = act.player < 0 ? null : fighters.get(act.player);
        if (List.of("ride", "use").contains(act.what) && f.isPassenger() || List.of("jump", "off", "boost", "swap").contains(act.what) && f.getVehicle() != a) { skipped.add(act); continue; }
        if (act.what.equals("use") && MountOracle.sated(a, act.item)) { skipped.add(act); continue; }
        switch (act.what) {
          case "hit" -> {
            // A client's hit comes before the level's time goes on, which a camel stamps (VMC-046d2).
            boolean stamps = a instanceof net.minecraft.world.entity.animal.camel.Camel;
            if (stamps) level.time--;
            a.hurtServer(level, level.damageSources().playerAttack(f), act.amount);
            if (stamps) level.time++;
          }
          // One that trusts players by now is not fed on.
          case "win" -> {
            if (!is(a, "isTrusting")) f.interactOn(a, net.minecraft.world.InteractionHand.MAIN_HAND, Vec3.ZERO);
          }
          case "hand" -> f.interactOn(a, net.minecraft.world.InteractionHand.MAIN_HAND, Vec3.ZERO);
          case "bare" -> {
            var held = f.getMainHandItem();
            f.setItemSlot(EquipmentSlot.MAINHAND, ItemStack.EMPTY);
            f.interactOn(a, net.minecraft.world.InteractionHand.MAIN_HAND, Vec3.ZERO);
            f.setItemSlot(EquipmentSlot.MAINHAND, held);
          }
          case "hurt" -> f.setLastHurtMob(a);
          case "hurt_by" -> {
            f.setLastHurtByMob(a); a.setLastHurtMob(f);
            lastSource.set(f, level.damageSources().mobAttack(a)); lastStamp.setLong(f, level.time);
          }
          case "love" -> a.setInLove(null);
          // A fox waits ten more tries before it may sleep: its goal drew its wait
          // from the random it had before the scene's.
          case "rest" -> {
            for (var g : ((net.minecraft.world.entity.ai.goal.GoalSelector)goalSelector.get(a)).getAvailableGoals())
              if (g.getGoal().getClass().getSimpleName().equals("SleepGoal"))
                MobAiOracle.field(g.getGoal().getClass(), "countdown").setInt(g.getGoal(), 10);
          }
          case "ride" -> { cooldown.setInt(f, 0); f.interactOn(a, net.minecraft.world.InteractionHand.MAIN_HAND, Vec3.ZERO); }
          case "use" -> {
            var held = ItemStack.EMPTY;
            if (act.item != null) { held = new ItemStack(BuiltInRegistries.ITEM.getValue(Identifier.parse(act.item))); held.setCount(Math.min(2, held.getMaxStackSize())); }
            f.setItemSlot(EquipmentSlot.MAINHAND, held);
            f.setShiftKeyDown(act.amount == 1); ((Rider)f).opened = false; cooldown.setInt(f, 0);
            try { f.interactOn(a, net.minecraft.world.InteractionHand.MAIN_HAND, Vec3.ZERO); }
            catch (ClassCastException e) {
              // Shears took something off, all but its last steps: an advancement, which asks for a server's player, and the sound.
              var off = ((net.minecraft.world.entity.item.ItemEntity)level.added.get(level.added.size() - 1)).getItem();
              a.playSound(off.get(net.minecraft.core.component.DataComponents.EQUIPPABLE).shearingSound().value());
            }
            f.setShiftKeyDown(false);
            var o = new JsonObject(); o.add("held", held(f.getMainHandItem())); o.addProperty("opened", ((Rider)f).opened);
            o.addProperty("riding", f.getVehicle() == a); uses.add(o);
            f.setItemSlot(EquipmentSlot.MAINHAND, ItemStack.EMPTY);
          }
          case "die" -> { var m = LivingEntity.class.getDeclaredMethod("dropEquipment", net.minecraft.server.level.ServerLevel.class); m.setAccessible(true); m.invoke(a, level); }
          // The stick a rider steers with, used, and another thing in its hand.
          case "boost" -> ((ItemSteerable)a).boost();
          case "swap" -> f.setItemSlot(EquipmentSlot.MAINHAND, new ItemStack(BuiltInRegistries.ITEM.getValue(Identifier.parse(act.item))));
          case "jump" -> { var j = (PlayerRideableJumping)a; if (j.canJump()) j.handleStartJump(50); }
          case "off" -> {
            f.setMainArm(act.amount == 1 ? HumanoidArm.LEFT : HumanoidArm.RIGHT);
            f.stopRiding();
            var o = new JsonObject(); o.addProperty("player", act.player); o.addProperty("mob", act.mob); o.addProperty("left", act.amount == 1);
            o.add("position", MobAiOracle.bits(f.position())); o.addProperty("pose", f.getPose().name()); offs.add(o);
            f.setPose(net.minecraft.world.entity.Pose.STANDING);
          }
          case "feed" -> a.ageUp(net.minecraft.world.entity.AgeableMob.getSpeedUpSecondsWhenFeeding(-a.getAge()), true);
          default -> throw new IllegalArgumentException(act.what);
        }
      }
      for (var d : drives) if (d.tick == t && fighters.get(d.player).getVehicle() instanceof Mob m) {
        var f = fighters.get(d.player);
        f.setYRot(d.yaw); f.setXRot(d.pitch);
        var from = m.position(); var to = from.add(d.step);
        // What the horse's client makes of its rider's look (`getRiddenRotation`).
        float yaw = net.minecraft.util.Mth.wrapDegrees(d.yaw), pitch = net.minecraft.util.Mth.wrapDegrees(d.pitch * 0.5F);
        if (m.onClimbable()) m.resetFallDistance();
        m.move(MoverType.PLAYER, d.step);
        m.absSnapTo(to.x, to.y, to.z, yaw, pitch);
        var moved = m.position().subtract(from);
        m.setOnGroundWithMovement(d.onGround, moved);
        level.driving = true; level.acted = m;
        m.doCheckFallDamage(moved.x, moved.y, moved.z, d.onGround);
        level.driving = false;
        var o = new JsonObject(); o.addProperty("tick", t); o.addProperty("player", d.player); o.addProperty("id", m.getId());
        o.add("position", MobAiOracle.bits(to)); o.addProperty("yaw", Float.floatToRawIntBits(yaw)); o.addProperty("pitch", Float.floatToRawIntBits(pitch));
        o.addProperty("on_ground", d.onGround); driven.add(o);
      }
      level.acting = List.of(); level.acted = null;
      // The players move first, as their connections do before the level ticks.
      var players = new JsonArray();
      for (int i = 0; i < fighters.size(); i++) {
        var f = fighters.get(i);
        var step = Vec3.ZERO;
        for (var w : walks) if (w.player == i && t >= w.from && t < w.to) step = w.step;
        if (step != Vec3.ZERO) f.setPos(f.position().add(step));
        f.setDeltaMovement(step);
        var o = new JsonObject(); o.addProperty("id", f.getId());
        o.add("position", MobAiOracle.bits(f.position())); o.add("movement", MobAiOracle.bits(step));
        o.addProperty("asleep", f.isSleeping()); o.addProperty("sleep", f.getSleepTimer());
        o.addProperty("width", f.getBbWidth()); o.addProperty("height", f.getBbHeight()); o.addProperty("eye", f.getEyeHeight());
        if (rides) { o.addProperty("yaw", Float.floatToRawIntBits(f.getYRot())); o.addProperty("pitch", Float.floatToRawIntBits(f.getXRot())); }
        players.add(o);
      }
      for (int i = 0; i < level.listed.size(); i++) MobAiOracle.follow((MobAiOracle.ServerFighter)level.listed.get(i), fighters.get(i));
      // Who is in the water, which a nautilus asks of whom it is angry at (VMC-046d3).
      if (!level.listed.isEmpty()) for (var f : fighters) wade.invoke(f);
      for (var f : fighters) if (f instanceof Rider r) r.ticking = true;
      for (var m : List.copyOf(mobs)) {
        level.turn = m;
        // A camel's sound at its block is its own (VMC-046d2).
        level.current = MountOracle.thinks(m) ? m : null;
        m.checkDespawn();
        m.setOldPosAndRot();
        m.tickCount++;
        m.tick();
        // `ServerLevel.tickPassenger` of a player, whose own tick is not played.
        for (var on : m.getPassengers()) if (on instanceof MobAiOracle.Fighter f) { f.setDeltaMovement(Vec3.ZERO); m.positionRider(f); }
        level.turn = null; level.current = null;
      }
      for (var f : fighters) if (!(f instanceof Rider r) || r.down == null) push.invoke(f);
      for (var f : fighters) if (f instanceof Rider r) {
        r.ticking = false;
        if (r.down != null) { r.setPos(r.down); r.setPose(net.minecraft.world.entity.Pose.STANDING); r.down = null; }
      }
      var row = new JsonArray();
      for (var m : mobs) {
        var r = new JsonObject();
        r.addProperty("id", m.getId());
        r.add("position", MobAiOracle.bits(m.position())); r.add("velocity", MobAiOracle.bits(m.getDeltaMovement()));
        r.addProperty("on_ground", m.onGround());
        r.addProperty("yaw", Float.floatToRawIntBits(m.getYRot()));
        r.addProperty("head", Float.floatToRawIntBits(m.getYHeadRot()));
        r.addProperty("body", Float.floatToRawIntBits(m.yBodyRot));
        r.addProperty("pitch", Float.floatToRawIntBits(m.getXRot()));
        r.addProperty("seed", seedOf(seedField, m)); r.addProperty("health", m.getHealth());
        r.addProperty("goals", MobAiOracle.running((net.minecraft.world.entity.ai.goal.GoalSelector)goalSelector.get(m)));
        if (!leads.isEmpty()) r.add("leash", leash(m, disabled));
        if (m instanceof net.minecraft.world.entity.animal.equine.Llama || TRACKED.contains(BuiltInRegistries.ENTITY_TYPE.getKey(m.getType()).toString())) {
          r.addProperty("targets", MobAiOracle.running((net.minecraft.world.entity.ai.goal.GoalSelector)targetSelector.get(m)));
          // What it struck of the players.
          var hits = new JsonArray();
          for (var f : fighters) for (var h : f.hits) if (h.get("by").getAsInt() == m.getId()) hits.add(h);
          r.add("hits", hits);
        }
        r.add("data", data(m));
        var sounds = new JsonArray(); for (var s : level.sounds.getOrDefault(m, List.of())) if (!broke(s)) sounds.add(s);
        r.add("sounds", sounds);
        row.add(r);
      }
      // What this tick added: a child (seeded now, it ticks from the next
      // tick) or a breeding's orb.
      for (var e : level.added) {
        var o = new JsonObject(); o.addProperty("tick", t);
        if (e instanceof Mob m) {
          m.getRandom().setSeed(9000L + m.getId());
          o.addProperty("type", BuiltInRegistries.ENTITY_TYPE.getKey(m.getType()).toString());
          o.addProperty("id", m.getId()); o.addProperty("seed", 9000L + m.getId());
          o.add("position", MobAiOracle.bits(m.position())); o.addProperty("yaw", Float.floatToRawIntBits(m.getYRot()));
          // Its head and body keep the constructor's random facing (`Math.random`).
          o.addProperty("head", Float.floatToRawIntBits(m.getYHeadRot())); o.addProperty("body", Float.floatToRawIntBits(m.yBodyRot));
          o.add("data", data(m)); o.addProperty("health", m.getHealth());
          o.add("velocity", MobAiOracle.bits(m.getDeltaMovement())); o.addProperty("shield", m.getInvulnerableTime());
          var gear = new JsonArray(); gear.add(held(m.getMainHandItem())); gear.add(held(m.getItemBySlot(EquipmentSlot.HEAD))); o.add("gear", gear);
          var bornGates = new JsonArray(); var bornSensors = new JsonArray();
          MobAiOracle.seedBrain(m, 9000L + m.getId(), bornGates, bornSensors);
          o.add("gates", bornGates.get(0)); o.add("sensors", bornSensors.get(0));
          sprung |= m.isPassenger();
          mobs.add(m); level.entities.add(m);
        } else if (e instanceof net.minecraft.world.entity.ExperienceOrb orb) {
          o.addProperty("orb", orb.getValue()); o.add("position", MobAiOracle.bits(orb.position()));
        } else if (e instanceof net.minecraft.world.entity.item.ItemEntity item) {
          o.addProperty("item", BuiltInRegistries.ITEM.getKey(item.getItem().getItem()).toString()); o.add("stack", held(item.getItem()));
          o.addProperty("count", item.getItem().getCount());
          o.add("position", MobAiOracle.bits(item.position()));
        } else {
          o.addProperty("other", BuiltInRegistries.ENTITY_TYPE.getKey(e.getType()).toString());
          o.add("position", MobAiOracle.bits(e.position()));
        }
        born.add(o);
      }
      level.added.clear();
      var tick = new JsonObject();
      tick.add("mobs", row);
      if (!walks.isEmpty() || rides || acts.stream().anyMatch(a -> a.what.equals("sleep"))) tick.add("players", players);
      if (rides) {
        var riders = new JsonArray(); var falls = new JsonArray();
        for (int i = 0; i < fighters.size(); i++) {
          var f = fighters.get(i);
          if (f.getVehicle() != null) {
            var o = new JsonObject(); o.addProperty("player", i); o.addProperty("mob", f.getVehicle().getId());
            o.add("position", MobAiOracle.bits(f.position())); riders.add(o);
          }
          for (var h : f.hits) if (h.get("type").getAsString().equals("minecraft:fall")) falls.add(i);
        }
        tick.add("riders", riders); tick.add("falls", falls); tick.add("offs", offs); tick.add("uses", uses);
      }
      if (!leads.isEmpty()) {
        // Sounds at a holder (a lead breaking) or a knot.
        var held = new JsonArray();
        for (var e : level.sounds.keySet()) for (var s : level.sounds.get(e)) if (!(e instanceof Mob) || broke(s)) held.add(s);
        tick.add("holder_sounds", held);
      }
      var edits = new JsonArray(); level.edits.forEach(edits::add); tick.add("edits", edits);
      tick.addProperty("level_seed", ((java.util.concurrent.atomic.AtomicLong)seedField.get(levelRandom)).get());
      level.edits.clear(); level.sounds.clear();
      var gone = new JsonArray();
      for (var m : mobs) if (m.getRemovalReason() == Entity.RemovalReason.DISCARDED) gone.add(m.getId());
      if (!gone.isEmpty()) tick.add("gone", gone);
      trace.add(tick);
      if (sprung || !gone.isEmpty()) break;
    }
    var out = new JsonObject(); out.addProperty("name", name);
    var bs = new JsonArray();
    for (var b : blocks) { var a = new JsonArray(); a.add(b.x()); a.add(b.y()); a.add(b.z()); a.add(net.minecraft.world.level.block.Block.getId(b.state())); bs.add(a); }
    out.add("blocks", bs); out.add("mobs", placed);
    var ps = new JsonArray(); int i = 0;
    for (var s : stands) {
      var o = new JsonObject(); o.addProperty("uuid", ++i); o.addProperty("id", fighters.get(i - 1).getId()); o.add("position", MobAiOracle.bits(s.position()));
      o.addProperty("mode", s.mode()); o.addProperty("mainhand", s.mainhand()); ps.add(o);
    }
    out.add("players", ps);
    var as = new JsonArray();
    for (var a : acts) if (!skipped.contains(a)) { var o = new JsonObject(); o.addProperty("tick", a.tick); o.addProperty("mob", a.mob); o.addProperty("what", a.what);
      o.addProperty("player", a.player); o.addProperty("amount", Float.floatToRawIntBits(a.amount)); o.addProperty("item", a.item); as.add(o); }
    out.add("drives", driven);
    out.add("acts", as); out.add("born", born); out.add("ticks", trace);
    var ls = new JsonArray();
    for (var l : leads) {
      var o = new JsonObject(); o.addProperty("mob", l.mob); o.addProperty("player", l.player);
      if (l.knot != null) o.add("knot", at(l.knot));
      if (l.by >= 0) o.addProperty("by", l.by);
      ls.add(o);
    }
    out.add("leads", ls); out.add("knots", knots);
    out.add("gates", gates); out.add("sensors", sensors);
    var opened = new JsonArray(); for (var p : level.open) opened.add(at(p));
    out.addProperty("bright", level.day); out.addProperty("thundering", level.storm);
    var lying = new JsonArray();
    for (var d : level.lying) {
      var o = new JsonObject(); o.add("position", MobAiOracle.bits(d.position())); o.addProperty("item", d.item()); o.addProperty("count", d.count());
      lying.add(o);
    }
    out.add("items", lying);
    out.add("open", opened); out.addProperty("gift", level.environmentAttributes().getDimensionValue(net.minecraft.world.attribute.EnvironmentAttributes.CAT_WAKING_UP_GIFT_CHANCE));
    return out;
  }

  static JsonObject cases(Farm level) throws Exception {
    var grass = net.minecraft.world.level.block.Blocks.GRASS_BLOCK.defaultBlockState();
    var mycelium = net.minecraft.world.level.block.Blocks.MYCELIUM.defaultBlockState();
    var shortGrass = net.minecraft.world.level.block.Blocks.SHORT_GRASS.defaultBlockState();
    var meadow = MobAiOracle.floor(63, 12, grass);
    var tufts = new ArrayList<>(meadow);
    for (int x = -3; x <= 3; x += 2) for (int z = -3; z <= 3; z += 2) tufts.add(new MobAiOracle.Block(x, 64, z, shortGrass));
    var creative = List.of(new MobAiOracle.Stand(new Vec3(4.5, 64, 4.5), "creative", null));
    var cases = new JsonArray();
    // Mobs tick one after another, each reading those before it as they
    // moved this tick (ValiMC's owner ticks them the same way).
    // Each animal wanders over its ground and looks at a creative player now and then.
    cases.add(run(level, "cow_wander", meadow, List.of(new Beast("minecraft:cow", new Vec3(.5, 64, .5), 0, 5L)), creative, List.of(), 600));
    cases.add(run(level, "mooshroom_wander", MobAiOracle.floor(63, 12, mycelium),
        List.of(new Beast("minecraft:mooshroom", new Vec3(.5, 64, .5), 90, 6L, 0, Map.of("type", "brown"))), creative, List.of(), 600));
    cases.add(run(level, "chicken_wander", meadow, List.of(new Beast("minecraft:chicken", new Vec3(.5, 70, .5), 0, 7L)), creative, List.of(), 600));
    // A sheared sheep and a lamb graze: the grass they eat turns to dirt, the
    // tufts they stand in go, the wool grows back.
    cases.add(run(level, "sheep_graze", tufts, List.of(new Beast("minecraft:sheep", new Vec3(.5, 64, .5), 0, 8L, 0, Map.of("color", 15, "sheared", true))),
        creative, List.of(), 1500));
    cases.add(run(level, "lamb_graze", tufts, List.of(new Beast("minecraft:sheep", new Vec3(-2.5, 64, 2.5), 45, 9L, -24000, Map.of("color", 6))),
        creative, List.of(), 800));
    // A rabbit hops about; one flees a survival player; one is tempted by a carrot.
    cases.add(run(level, "rabbit_hop", meadow, List.of(new Beast("minecraft:rabbit", new Vec3(.5, 64, .5), 0, 10L, 0, Map.of("type", 1))), creative, List.of(), 600));
    cases.add(run(level, "rabbit_flee", meadow, List.of(new Beast("minecraft:rabbit", new Vec3(.5, 64, .5), 0, 11L)),
        List.of(new MobAiOracle.Stand(new Vec3(3.5, 64, 2.5), "survival", null)), List.of(), 300));
    cases.add(run(level, "rabbit_tempt", meadow, List.of(new Beast("minecraft:rabbit", new Vec3(.5, 64, .5), 0, 12L)),
        List.of(new MobAiOracle.Stand(new Vec3(6.5, 64, -3.5), "survival", "minecraft:carrot")), List.of(), 300));
    // A stray cat (VMC-044a3) wanders past a creative player; one creeps
    // away from a survival player, crouching and then sprinting; one creeps
    // toward a player holding cod.
    cases.add(run(level, "cat_wander", meadow, List.of(new Beast("minecraft:cat", new Vec3(.5, 64, .5), 0, 40L)), creative, List.of(), 600));
    cases.add(run(level, "cat_avoid", meadow, List.of(new Beast("minecraft:cat", new Vec3(.5, 64, .5), 0, 41L)),
        List.of(new MobAiOracle.Stand(new Vec3(4.5, 64, 2.5), "survival", null)), List.of(), 300));
    // A cat hunts a still rabbit: it leaps at it and strikes it dead.
    cases.add(run(level, "cat_hunt", meadow, List.of(new Beast("minecraft:cat", new Vec3(.5, 64, .5), 0, 43L),
        new Beast("minecraft:rabbit", new Vec3(4.5, 64, 2.5), 0, 44L, 0, Map.of("no_ai", true))), creative, List.of(), 400));
    cases.add(run(level, "cat_tempt", meadow, List.of(new Beast("minecraft:cat", new Vec3(.5, 64, .5), 0, 42L)),
        List.of(new MobAiOracle.Stand(new Vec3(6.5, 64, -3.5), "survival", "minecraft:cod")), List.of(), 400));
    // A cow in love walks to a still partner in love and they breed: a calf
    // and an orb where it stood; love and age as breeding leaves them.
    cases.add(run(level, "cow_breed", meadow, List.of(new Beast("minecraft:cow", new Vec3(.5, 64, .5), 0, 13L),
        new Beast("minecraft:cow", new Vec3(5.5, 64, 3.5), 180, 14L, 0, Map.of("no_ai", true))), creative,
        List.of(new Act(0, 0, "love"), new Act(2, 1, "love")), 120));
    // A calf follows a still parent; a fed piglet grows up sooner; a cow's
    // love runs out with its hearts.
    cases.add(run(level, "calf_follow", meadow, List.of(new Beast("minecraft:cow", new Vec3(.5, 64, .5), 0, 15L, -2000, Map.of()),
        new Beast("minecraft:cow", new Vec3(6.5, 64, 4.5), 0, 16L, 0, Map.of("no_ai", true))), creative, List.of(), 400));
    // Animals reading animals that move this tick: a calf follows its
    // wandering parent, which ticks before it; two cows in love walk to each
    // other and breed.
    cases.add(run(level, "calf_follow_walking", meadow, List.of(new Beast("minecraft:cow", new Vec3(6.5, 64, 4.5), 0, 17L),
        new Beast("minecraft:cow", new Vec3(.5, 64, .5), 0, 18L, -2000, Map.of())), creative, List.of(), 600));
    cases.add(run(level, "cow_breed_walking", meadow, List.of(new Beast("minecraft:cow", new Vec3(.5, 64, .5), 0, 19L),
        new Beast("minecraft:cow", new Vec3(5.5, 64, 3.5), 180, 20L)), creative,
        List.of(new Act(0, 0, "love"), new Act(0, 1, "love")), 200));
    cases.add(run(level, "piglet_grow", meadow, List.of(new Beast("minecraft:pig", new Vec3(.5, 64, .5), 0, 23L, -100, Map.of())), creative,
        List.of(new Act(10, 0, "feed"), new Act(30, 0, "feed")), 200));
    cases.add(run(level, "cow_love", meadow, List.of(new Beast("minecraft:cow", new Vec3(.5, 64, .5), 0, 24L)), creative,
        List.of(new Act(0, 0, "love")), 650));
    // Leads (VMC-043c3): a cow led by a walking player (pulled, following,
    // kept near); a pig whose player walks a square (the lead turns it); a
    // lead pulled past 12 blocks breaks; a sheep tied to a fence knot.
    var survivor = List.of(new MobAiOracle.Stand(new Vec3(2.5, 64, 0.5), "survival", null));
    cases.add(run(level, "lead_walk", meadow, List.of(new Beast("minecraft:cow", new Vec3(.5, 64, .5), 0, 30L)), survivor, List.of(),
        List.of(new Lead(0, 0, null)), List.of(new Walk(0, 20, 60, new Vec3(0.25, 0, 0)), new Walk(0, 150, 170, new Vec3(-0.3, 0, 0.2))), 400));
    cases.add(run(level, "lead_turn", meadow, List.of(new Beast("minecraft:pig", new Vec3(.5, 64, .5), 0, 31L)), survivor, List.of(),
        List.of(new Lead(0, 0, null)), List.of(new Walk(0, 10, 35, new Vec3(0.3, 0, 0)), new Walk(0, 35, 60, new Vec3(0, 0, 0.3)),
            new Walk(0, 60, 85, new Vec3(-0.3, 0, 0)), new Walk(0, 85, 110, new Vec3(0, 0, -0.3))), 300));
    cases.add(run(level, "lead_break", meadow, List.of(new Beast("minecraft:cow", new Vec3(.5, 64, .5), 0, 32L)),
        List.of(new MobAiOracle.Stand(new Vec3(3.5, 64, 0.5), "survival", null)), List.of(),
        List.of(new Lead(0, 0, null)), List.of(new Walk(0, 30, 31, new Vec3(13, 0, 0))), 120));
    var fenced = new ArrayList<>(tufts);
    fenced.add(new MobAiOracle.Block(5, 64, 0, net.minecraft.world.level.block.Blocks.OAK_FENCE.defaultBlockState()));
    cases.add(run(level, "knot_tether", fenced, List.of(new Beast("minecraft:sheep", new Vec3(.5, 64, .5), 0, 33L, 0, Map.of("color", 3))),
        creative, List.of(), List.of(new Lead(0, -1, new BlockPos(5, 64, 0))), List.of(), 800));
    wolves(level, meadow, creative, cases);
    cats(level, meadow, creative, cases);
    ocelots(level, meadow, cases);
    // Fliers roam further.
    parrots(level, MobAiOracle.floor(63, 30, grass), cases);
    foxes(level, MobAiOracle.floor(63, 20, grass), cases);
    pandas(level, pen(meadow, 12), cases);
    bears(level, pen(meadow, 12), cases);
    EquineOracle.scenes(level, meadow, creative, cases);
    var out = new JsonObject(); out.addProperty("version", "26.3");
    out.addProperty("server_sha1", "33680f5f2ac32864d6d7cf5e56a705fdb3e05f4c"); out.add("cases", cases);
    out.add("breeding", breeding(level));
    out.add("spawns", spawns(level));
    out.add("drops", drops(level));
    return out;
  }

  /** Blocks laid over `ground`, those already there replaced. */
  static List<MobAiOracle.Block> with(List<MobAiOracle.Block> ground, MobAiOracle.Block... more) {
    var out = new ArrayList<>(ground); out.addAll(List.of(more)); return out;
  }

  /** Tame cats (VMC-043h), and a stray that fish tames or that hunts a baby turtle. */
  static void cats(Farm level, List<MobAiOracle.Block> meadow, List<MobAiOracle.Stand> creative, JsonArray cases) throws Exception {
    var cat = "minecraft:cat";
    var none = List.<Lead>of();
    var owner = List.of(new MobAiOracle.Stand(new Vec3(4.5, 64, 4.5), "survival", null));
    var own = Map.<String, Object>of("owner", 0);
    // The second fish tames it; bare hands make it stand and sit.
    var fish = new ArrayList<Act>(List.of(new Act(40, 0, "hand", 0), new Act(70, 0, "hand", 0)));
    for (int i = 4; i < 12; i++) fish.add(new Act(10 + i * 25, 0, "bare", 0));
    cases.add(run(level, "cat_fish", meadow, List.of(new Beast(cat, new Vec3(.5, 64, .5), 0, 80L)),
        List.of(new MobAiOracle.Stand(new Vec3(4.5, 64, 2.5), "creative", "minecraft:cod")), fish, 400));
    // Tame: it follows its owner's walk, then teleports to where it went.
    cases.add(run(level, "cat_follow", meadow, List.of(new Beast(cat, new Vec3(.5, 64, .5), 0, 81L, 0, Map.of("owner", 0, "collar", 5))),
        List.of(new MobAiOracle.Stand(new Vec3(-2.5, 64, 0.5), "survival", null)), List.of(), none,
        List.of(new Walk(0, 40, 90, new Vec3(0.28, 0, 0)), new Walk(0, 200, 201, new Vec3(-22, 0, 4)), new Walk(0, 300, 301, new Vec3(20, 0, -9))), 600));
    // It sits while told to; another player strikes it, and it runs.
    cases.add(run(level, "cat_sit", meadow, List.of(new Beast(cat, new Vec3(.5, 64, .5), 0, 82L, 0, Map.of("owner", 0, "ordered", true))),
        List.of(owner.get(0), new MobAiOracle.Stand(new Vec3(-2.5, 64, 6.5), "survival", null)),
        List.of(new Act(120, 0, "hand", 0), new Act(170, 0, "hand", 0), new Act(230, 0, "hit", 1, 1.0F)), 500));
    var foot = net.minecraft.world.level.block.Blocks.BED.pick(net.minecraft.world.item.DyeColor.RED).defaultBlockState().setValue(net.minecraft.world.level.block.HorizontalDirectionalBlock.FACING, net.minecraft.core.Direction.EAST);
    var head = foot.setValue(net.minecraft.world.level.block.BedBlock.PART, net.minecraft.world.level.block.state.properties.BedPart.HEAD);
    // Left alone it lies on a bed, and sits on the bed's foot.
    var room = with(meadow, new MobAiOracle.Block(-4, 64, 3, foot), new MobAiOracle.Block(-3, 64, 3, head));
    cases.add(run(level, "cat_bed", room, List.of(new Beast(cat, new Vec3(.5, 64, .5), 0, 83L, 0, own)), owner, List.of(), 1200));
    // It sits on a lit furnace or a closed chest, not on a cold or open one.
    var furnace = net.minecraft.world.level.block.Blocks.FURNACE.defaultBlockState();
    var chest = net.minecraft.world.level.block.Blocks.CHEST.defaultBlockState();
    level.open = Set.of(new BlockPos(1, 64, 2));
    cases.add(run(level, "cat_chest", with(meadow, new MobAiOracle.Block(1, 64, 2, chest), new MobAiOracle.Block(-5, 64, -2, chest),
        new MobAiOracle.Block(2, 64, -1, furnace)), List.of(new Beast(cat, new Vec3(.5, 64, .5), 0, 84L, 0, own)), owner, List.of(), 1500));
    level.open = Set.of();
    cases.add(run(level, "cat_furnace", with(meadow, new MobAiOracle.Block(1, 64, 2, furnace),
        new MobAiOracle.Block(-3, 64, -2, furnace.setValue(net.minecraft.world.level.block.AbstractFurnaceBlock.LIT, true))),
        List.of(new Beast(cat, new Vec3(.5, 64, .5), 0, 85L, 0, own)), owner, List.of(), 1500));
    // Two cats of a sleeper: one lies down beside it, and may bring a gift
    // as it wakes, over and over; the next bed is the other's.
    level.env = net.minecraft.world.attribute.EnvironmentAttributeSystem.builder().addConstantLayer(
        net.minecraft.world.attribute.EnvironmentAttributes.CAT_WAKING_UP_GIFT_CHANCE, v -> 0.7F).build();
    var nights = new ArrayList<Act>();
    for (int i = 0; i < 6; i++) { nights.add(new Act(20 + i * 200, 0, "sleep", 0)); nights.add(new Act(170 + i * 200, 0, "wake", 0)); }
    cases.add(run(level, "cat_night", room, List.of(new Beast(cat, new Vec3(.5, 64, .5), 0, 86L, 0, own), new Beast(cat, new Vec3(2.5, 64, -3.5), 0, 87L, 0, own)),
        List.of(new MobAiOracle.Stand(new Vec3(-2.5, 64.6875, 3.5), "survival", null)), nights, 1300));
    level.env = net.minecraft.world.attribute.EnvironmentAttributeSystem.builder().build();
    // Two tame cats in love breed: the kitten is their owner's.
    cases.add(run(level, "cat_breed", meadow, List.of(new Beast(cat, new Vec3(.5, 64, .5), 0, 88L, 0, Map.of("owner", 0, "collar", 14)),
        new Beast(cat, new Vec3(5.5, 64, 3.5), 180, 89L, 0, Map.of("owner", 0, "collar", 11, "variant", "minecraft:siamese"))), owner,
        List.of(new Act(0, 0, "love"), new Act(0, 1, "love")), 250));
    cases.add(run(level, "cat_turtle", meadow, List.of(new Beast(cat, new Vec3(.5, 64, .5), 0, 90L),
        new Beast("minecraft:turtle", new Vec3(5.5, 64, 2.5), 0, 91L, -24000, Map.of("no_ai", true))), creative, List.of(), 400));
  }

  /** Ocelots (VMC-043h): one flees players, fish tempts it and wins its trust, it hunts. */
  static void ocelots(Farm level, List<MobAiOracle.Block> meadow, JsonArray cases) throws Exception {
    var ocelot = "minecraft:ocelot";
    var away = List.of(new MobAiOracle.Stand(new Vec3(4.5, 64, 4.5), "creative", null));
    cases.add(run(level, "ocelot_wander", meadow, List.of(new Beast(ocelot, new Vec3(.5, 64, .5), 0, 100L),
        new Beast(ocelot, new Vec3(-4.5, 64, 2.5), 0, 101L, -24000, Map.of())), away, List.of(), 600));
    cases.add(run(level, "ocelot_flee", meadow, List.of(new Beast(ocelot, new Vec3(.5, 64, .5), 0, 102L),
        new Beast(ocelot, new Vec3(-2.5, 64, .5), 0, 103L, 0, Map.of("trusting", true))),
        List.of(new MobAiOracle.Stand(new Vec3(4.5, 64, 4.5), "survival", null)), List.of(), 400));
    // Fed over and over by who holds the fish, near and far.
    var fish = new ArrayList<Act>();
    for (int i = 0; i < 40; i++) fish.add(new Act(20 + i * 15, 0, "win", 0));
    cases.add(run(level, "ocelot_trust", meadow, List.of(new Beast(ocelot, new Vec3(.5, 64, .5), 0, 114L)),
        List.of(new MobAiOracle.Stand(new Vec3(3.5, 64, 2.5), "creative", "minecraft:cod")), fish, 700));
    // One that moves scares it off, not one that trusts players.
    cases.add(run(level, "ocelot_scare", meadow, List.of(new Beast(ocelot, new Vec3(.5, 64, .5), 0, 105L),
        new Beast(ocelot, new Vec3(1.5, 64, -2.5), 0, 106L, 0, Map.of("trusting", true))),
        List.of(new MobAiOracle.Stand(new Vec3(5.5, 64, 2.5), "creative", "minecraft:salmon")), List.of(), List.of(),
        List.of(new Walk(0, 60, 100, new Vec3(-0.08, 0, 0)), new Walk(0, 160, 220, new Vec3(0.05, 0, 0.02))), 500));
    cases.add(run(level, "ocelot_hunt", meadow, List.of(new Beast(ocelot, new Vec3(.5, 64, .5), 0, 107L),
        new Beast("minecraft:chicken", new Vec3(6.5, 64, 3.5), 0, 108L, 0, Map.of("no_ai", true))), away, List.of(), 400));
    cases.add(run(level, "ocelot_breed", meadow, List.of(new Beast(ocelot, new Vec3(.5, 64, .5), 0, 109L, 0, Map.of("trusting", true)),
        new Beast(ocelot, new Vec3(5.5, 64, 3.5), 180, 110L, 0, Map.of("trusting", true))),
        away, List.of(new Act(0, 0, "love"), new Act(0, 1, "love")), 250));
  }

  /** Parrots (VMC-043h): in the trees, the open and a pond; among mobs; tamed, following and sitting. */
  static void parrots(Farm level, List<MobAiOracle.Block> meadow, JsonArray cases) throws Exception {
    var parrot = "minecraft:parrot";
    var none = List.<Lead>of();
    var away = List.of(new MobAiOracle.Stand(new Vec3(12.5, 64, 12.5), "creative", null));
    var log = net.minecraft.world.level.block.Blocks.JUNGLE_LOG.defaultBlockState();
    var leaves = net.minecraft.world.level.block.Blocks.JUNGLE_LEAVES.defaultBlockState();
    var tree = new ArrayList<>(meadow);
    for (int y = 64; y < 68; y++) tree.add(new MobAiOracle.Block(3, y, 3, log));
    for (int x = 1; x <= 5; x++) for (int z = 1; z <= 5; z++) for (int y = 68; y < 70; y++) tree.add(new MobAiOracle.Block(x, y, z, leaves));
    cases.add(run(level, "parrot_tree", tree, List.of(new Beast(parrot, new Vec3(.5, 64, .5), 0, 120L),
        new Beast(parrot, new Vec3(-5.5, 64, 2.5), 0, 121L, 0, Map.of("parrot", 3))), away, List.of(), 1000));
    var stone = net.minecraft.world.level.block.Blocks.STONE.defaultBlockState();
    var hills = new ArrayList<>(meadow);
    for (int x = -8; x <= 8; x++) for (int z = -8; z <= 8; z++) if ((x * 7 + z * 13 & 7) < 2) hills.add(new MobAiOracle.Block(x, 64, z, stone));
    cases.add(run(level, "parrot_open", hills, List.of(new Beast(parrot, new Vec3(.5, 65, .5), 0, 122L)), away, List.of(), 1500));
    var water = net.minecraft.world.level.block.Blocks.WATER.defaultBlockState();
    var pond = new ArrayList<MobAiOracle.Block>();
    for (var b : meadow) if (b.y() != 63 || Math.abs(b.x()) > 3 || Math.abs(b.z()) > 3) pond.add(b);
    for (int x = -3; x <= 3; x++) for (int z = -3; z <= 3; z++) {
      pond.add(new MobAiOracle.Block(x, 63, z, water)); pond.add(new MobAiOracle.Block(x, 62, z, stone));
    }
    cases.add(run(level, "parrot_pond", pond, List.of(new Beast(parrot, new Vec3(.5, 63, .5), 0, 123L)), away, List.of(), 600));
    // It follows a cow, and imitates the zombie and the creeper.
    var still = Map.<String, Object>of("no_ai", true);
    cases.add(run(level, "parrot_mobs", meadow, List.of(new Beast(parrot, new Vec3(.5, 64, .5), 0, 124L),
        new Beast("minecraft:cow", new Vec3(4.5, 64, 4.5), 0, 125L), new Beast("minecraft:zombie", new Vec3(-10.5, 64, 5.5), 0, 126L, 0, still),
        new Beast("minecraft:creeper", new Vec3(-10.5, 64, -5.5), 0, 127L, 0, still)), away, List.of(), 2500));
    var seeds = new ArrayList<Act>();
    for (int i = 0; i < 30; i++) seeds.add(new Act(10 + i * 10, 0, "hand", 0));
    for (int i = 30; i < 40; i++) seeds.add(new Act(10 + i * 20, 0, "bare", 0));
    cases.add(run(level, "parrot_seeds", meadow, List.of(new Beast(parrot, new Vec3(.5, 64, .5), 0, 128L)),
        List.of(new MobAiOracle.Stand(new Vec3(3.5, 64, 2.5), "creative", "minecraft:wheat_seeds")), seeds, 900));
    cases.add(run(level, "parrot_follow", tree, List.of(new Beast(parrot, new Vec3(.5, 64, .5), 0, 129L, 0, Map.of("owner", 0, "parrot", 2))),
        List.of(new MobAiOracle.Stand(new Vec3(-2.5, 64, 0.5), "survival", null)), List.of(), none,
        List.of(new Walk(0, 40, 90, new Vec3(0.28, 0, 0)), new Walk(0, 200, 201, new Vec3(-22, 0, 4)), new Walk(0, 300, 301, new Vec3(16, 0, -2))), 600));
    cases.add(run(level, "parrot_sit", meadow, List.of(new Beast(parrot, new Vec3(.5, 64, .5), 0, 130L, 0, Map.of("owner", 0, "ordered", true))),
        List.of(new MobAiOracle.Stand(new Vec3(4.5, 64, 4.5), "survival", null), new MobAiOracle.Stand(new Vec3(-2.5, 64, 6.5), "survival", null)),
        List.of(new Act(120, 0, "hand", 0), new Act(240, 0, "hand", 0), new Act(330, 0, "hit", 1, 1.0F)), 500));
    // On a lead it neither follows nor lands.
    cases.add(run(level, "parrot_lead", meadow, List.of(new Beast(parrot, new Vec3(.5, 64, .5), 0, 131L), new Beast("minecraft:cow", new Vec3(4.5, 64, 4.5), 0, 132L)),
        List.of(new MobAiOracle.Stand(new Vec3(-2.5, 64, 0.5), "survival", null)), List.of(), List.of(new Lead(0, 0, null)),
        List.of(new Walk(0, 60, 110, new Vec3(-0.15, 0, 0))), 500));
  }

  /** One stands, as a scene's players do. */
  static List<MobAiOracle.Stand> at(double x, double z, String mode, String item) {
    return List.of(new MobAiOracle.Stand(new Vec3(x, 64, z), mode, item));
  }

  static MobAiOracle.Block block(int x, int y, int z, net.minecraft.world.level.block.state.BlockState state) { return new MobAiOracle.Block(x, y, z, state); }

  /** Foxes (VMC-043i): by night and by day, their prey, those they run from, what they carry and whom they trust. */
  static void foxes(Farm level, List<MobAiOracle.Block> meadow, JsonArray cases) throws Exception {
    var fox = "minecraft:fox";
    var none = List.<Lead>of();
    var still = Map.<String, Object>of("no_ai", true);
    var away = at(14.5, 14.5, "creative", null);
    cases.add(run(level, "fox_wander", meadow, List.of(new Beast(fox, new Vec3(.5, 64, .5), 0, 200L),
        new Beast(fox, new Vec3(-4.5, 64, 2.5), 0, 201L, -24000, Map.of("fox", "snow"))), away, List.of(), 1500));
    // It runs from a player that comes near, not one it trusts; a sneaking
    // one's steps it hears as any other's.
    cases.add(run(level, "fox_flee", meadow, List.of(new Beast(fox, new Vec3(.5, 64, .5), 0, 202L),
        new Beast(fox, new Vec3(-2.5, 64, .5), 0, 203L, 0, Map.of("trusted", 0))), at(12.5, 4.5, "survival", null), List.of(), none,
        List.of(new Walk(0, 60, 120, new Vec3(-0.15, 0, 0)), new Walk(0, 250, 300, new Vec3(0, 0, -0.12))), 600));
    cases.add(run(level, "fox_wolf", meadow, List.of(new Beast(fox, new Vec3(.5, 64, .5), 0, 204L),
        new Beast("minecraft:wolf", new Vec3(5.5, 64, 2.5), 0, 205L, 0, still)), away, List.of(), 400));
    // It stalks a chicken, crouches and pounces; in the snow it may land on
    // its head.
    cases.add(run(level, "fox_stalk", meadow, List.of(new Beast(fox, new Vec3(.5, 64, .5), 0, 206L),
        new Beast("minecraft:chicken", new Vec3(9.5, 64, 5.5), 0, 207L, 0, still)), away, List.of(), 800));
    var snow = net.minecraft.world.level.block.Blocks.SNOW.defaultBlockState().setValue(net.minecraft.world.level.block.SnowLayerBlock.LAYERS, 2);
    var white = new ArrayList<>(meadow);
    for (int x = -16; x <= 16; x++) for (int z = -16; z <= 16; z++) white.add(block(x, 64, z, snow));
    for (int i = 0; i < 4; i++)
      cases.add(run(level, "fox_snow_" + i, white, List.of(new Beast(fox, new Vec3(.5, 64.125, .5), 0, 210L + i),
          new Beast("minecraft:rabbit", new Vec3(9.5, 64.125, 5.5), 0, 220L, 0, still)), away, List.of(), 500));
    cases.add(run(level, "fox_fish", meadow, List.of(new Beast(fox, new Vec3(.5, 64, .5), 0, 230L, 0, Map.of("fox", "snow")),
        new Beast("minecraft:salmon", new Vec3(6.5, 64, 3.5), 0, 231L, 0, still)), away, List.of(), 500));
    cases.add(run(level, "fox_turtle", meadow, List.of(new Beast(fox, new Vec3(.5, 64, .5), 0, 232L),
        new Beast("minecraft:turtle", new Vec3(6.5, 64, 3.5), 0, 233L, -24000, still)), away, List.of(), 500));
    // By day it seeks a roof and sleeps there until someone comes near.
    var roof = new ArrayList<>(meadow);
    var leaves = net.minecraft.world.level.block.Blocks.SPRUCE_LEAVES.defaultBlockState();
    for (int x = -3; x <= 3; x++) for (int z = -3; z <= 3; z++) roof.add(block(x, 67, z, leaves));
    level.day = true;
    cases.add(run(level, "fox_sleep", roof, List.of(new Beast(fox, new Vec3(.5, 64, .5), 0, 234L)), at(17.5, .5, "survival", null),
        List.of(new Act(0, 0, "rest")), none, List.of(new Walk(0, 500, 540, new Vec3(-0.2, 0, 0)), new Walk(0, 620, 700, new Vec3(0.2, 0, 0))), 1200));
    cases.add(run(level, "fox_shelter", roof, List.of(new Beast(fox, new Vec3(8.5, 64, 6.5), 0, 235L)), away, List.of(new Act(0, 0, "rest")), 1500));
    // A blow wakes it.
    cases.add(run(level, "fox_woken", roof, List.of(new Beast(fox, new Vec3(.5, 64, .5), 0, 236L, 0, Map.of("trusted", 0))), at(5.5, .5, "survival", null),
        List.of(new Act(0, 0, "rest"), new Act(200, 0, "hit", 0, 1.0F)), 500));
    level.day = false;
    // It fetches what lies about, lets it go for food, and eats that in time.
    level.lying = List.of(new MobAiOracle.Drop(new Vec3(4.5, 64, 2.5), "minecraft:stick", 3), new MobAiOracle.Drop(new Vec3(-6.5, 64, 5.5), "minecraft:apple", 1));
    cases.add(run(level, "fox_items", meadow, List.of(new Beast(fox, new Vec3(.5, 64, .5), 0, 237L)), away, List.of(), 1800));
    level.lying = List.of();
    cases.add(run(level, "fox_eats", meadow, List.of(new Beast(fox, new Vec3(.5, 64, .5), 0, 238L, 0, Map.of("holds", "minecraft:cooked_chicken"))), away, List.of(), 900));
    // Chorus fruit moves one (among pillars, some spots refuse it); a stew's flowers act on another.
    var pillars = new ArrayList<>(meadow);
    for (int x = -8; x <= 8; x += 3) for (int z = -8; z <= 8; z += 4) pillars.add(new MobAiOracle.Block(x, 64, z, net.minecraft.world.level.block.Blocks.STONE.defaultBlockState()));
    // How high it may take one is the dimension's.
    var dimension = MobAiOracle.unsafe.objectFieldOffset(net.minecraft.world.level.Level.class.getDeclaredField("dimensionTypeRegistration"));
    MobAiOracle.unsafe.putObject(level, dimension, level.lookup.lookupOrThrow(Registries.DIMENSION_TYPE)
        .getOrThrow(net.minecraft.world.level.dimension.BuiltinDimensionTypes.OVERWORLD));
    for (long seed : new long[] {244L, 245L, 246L})
      cases.add(run(level, "fox_chorus_" + seed, pillars, List.of(new Beast(fox, new Vec3(.5, 64, .5), 0, seed, 0, Map.of("holds", "minecraft:chorus_fruit"))), away, List.of(), 700));
    MobAiOracle.unsafe.putObject(level, dimension, null);
    cases.add(run(level, "fox_stew", meadow, List.of(new Beast(fox, new Vec3(.5, 64, .5), 0, 247L, 0, Map.of("stew", 160))), away, List.of(), 800));
    var bush = net.minecraft.world.level.block.Blocks.SWEET_BERRY_BUSH.defaultBlockState();
    var age = net.minecraft.world.level.block.SweetBerryBushBlock.AGE;
    cases.add(run(level, "fox_berries", with(meadow, block(4, 64, 3, bush.setValue(age, 3)), block(-5, 64, 1, bush.setValue(age, 2)),
        block(2, 64, -4, bush.setValue(age, 1))), List.of(new Beast(fox, new Vec3(.5, 64, .5), 0, 239L)), away, List.of(), 2500));
    // It turns on who struck the player it trusts.
    cases.add(run(level, "fox_defend", meadow, List.of(new Beast(fox, new Vec3(.5, 64, .5), 0, 240L, 0, Map.of("trusted", 0)),
        new Beast("minecraft:cow", new Vec3(8.5, 64, 5.5), 0, 241L, 0, still)), at(4.5, 4.5, "survival", null), List.of(new Act(20, 1, "hurt_by", 0)), 500));
    cases.add(run(level, "fox_breed", meadow, List.of(new Beast(fox, new Vec3(.5, 64, .5), 0, 242L),
        new Beast(fox, new Vec3(5.5, 64, 3.5), 180, 243L, 0, Map.of("fox", "snow"))), away, List.of(new Act(0, 0, "love"), new Act(0, 1, "love")), 400));
    cases.add(run(level, "fox_kit", meadow, List.of(new Beast(fox, new Vec3(.5, 64, .5), 0, 244L, 0, Map.of()),
        new Beast(fox, new Vec3(7.5, 64, 4.5), 0, 245L, -24000, Map.of())), away, List.of(new Act(200, 0, "hit", 0, 1.0F)), 800));
  }

  /** `ground` walled in, so that who roams stays on it. */
  static List<MobAiOracle.Block> pen(List<MobAiOracle.Block> ground, int r) {
    var stone = net.minecraft.world.level.block.Blocks.STONE.defaultBlockState();
    var out = new ArrayList<>(ground);
    for (int i = -r; i <= r; i++) for (int y = 64; y < 67; y++) {
      out.add(block(i, y, -r, stone)); out.add(block(i, y, r, stone));
      if (Math.abs(i) < r) { out.add(block(-r, y, i, stone)); out.add(block(r, y, i, stone)); }
    }
    return out;
  }

  /** Pandas (VMC-043i): their personalities, bamboo, storms, blows and breeding. */
  static void pandas(Farm level, List<MobAiOracle.Block> meadow, JsonArray cases) throws Exception {
    var panda = "minecraft:panda";
    var none = List.<Lead>of();
    var still = Map.<String, Object>of("no_ai", true);
    var away = at(10.5, 10.5, "creative", null);
    var seed = 300L;
    // One of each personality, a brown or a weak one only by both genes.
    for (var genes : List.of("normal,lazy", "lazy,normal", "worried,weak", "playful,normal", "brown,brown", "weak,weak", "aggressive,normal", "weak,playful")) {
      var name = "panda_" + genes.replace(",", "_");
      cases.add(run(level, name, meadow, List.of(new Beast(panda, new Vec3(.5, 64, .5), 0, seed++, 0, Map.of("genes", genes)),
          new Beast(panda, new Vec3(-4.5, 64, 3.5), 0, seed++, -24000, Map.of("genes", genes))), away, List.of(), 1500));
    }
    // It takes bamboo and cake from the ground, sits down and eats.
    level.lying = List.of(new MobAiOracle.Drop(new Vec3(4.5, 64, 2.5), "minecraft:bamboo", 3), new MobAiOracle.Drop(new Vec3(-3.5, 64, 5.5), "minecraft:cake", 1),
        new MobAiOracle.Drop(new Vec3(1.5, 64, 1.5), "minecraft:stick", 1));
    cases.add(run(level, "panda_items", meadow, List.of(new Beast(panda, new Vec3(.5, 64, .5), 0, 330L, 0, Map.of("genes", "normal,normal"))), away, List.of(), 1500));
    level.lying = List.of();
    var fed = new ArrayList<Act>();
    for (int i = 0; i < 12; i++) fed.add(new Act(20 + i * 60, 0, "hand", 0));
    cases.add(run(level, "panda_fed", meadow, List.of(new Beast(panda, new Vec3(.5, 64, .5), 0, 331L, 0, Map.of("genes", "normal,normal"))),
        at(3.5, 2.5, "survival", "minecraft:bamboo"), fed, 900));
    cases.add(run(level, "panda_cub_fed", meadow, List.of(new Beast(panda, new Vec3(.5, 64, .5), 0, 332L, -24000, Map.of("genes", "playful,normal"))),
        at(3.5, 2.5, "creative", "minecraft:bamboo"), fed, 900));
    // A lazy one lies on its back until a hand turns it over.
    var bare = new ArrayList<Act>();
    for (int i = 0; i < 30; i++) bare.add(new Act(50 + i * 50, 0, "bare", 0));
    cases.add(run(level, "panda_back", meadow, List.of(new Beast(panda, new Vec3(.5, 64, .5), 0, 333L, 0, Map.of("genes", "lazy,lazy"))),
        at(3.5, 2.5, "creative", null), bare, 1600));
    cases.add(run(level, "panda_tempt", meadow, List.of(new Beast(panda, new Vec3(.5, 64, .5), 0, 334L, 0, Map.of("genes", "normal,normal"))),
        at(6.5, -3.5, "survival", "minecraft:bamboo"), List.of(), 500));
    // Thunder scares a worried one, and so do players and monsters near it.
    level.storm = true;
    cases.add(run(level, "panda_storm", meadow, List.of(new Beast(panda, new Vec3(.5, 64, .5), 0, 335L, 0, Map.of("genes", "worried,worried")),
        new Beast(panda, new Vec3(-4.5, 64, 3.5), 0, 336L, 0, Map.of("genes", "normal,normal"))), at(3.5, 2.5, "survival", "minecraft:bamboo"),
        List.of(new Act(50, 0, "hand", 0)), 500));
    level.storm = false;
    cases.add(run(level, "panda_afraid", meadow, List.of(new Beast(panda, new Vec3(.5, 64, .5), 0, 337L, 0, Map.of("genes", "worried,worried")),
        new Beast("minecraft:zombie", new Vec3(-3.5, 64, 3.5), 0, 338L, 0, still)), at(5.5, 2.5, "survival", null), List.of(), 500));
    // Struck, one bites back once and an aggressive one goes on; one near
    // that is aggressive joins in.
    cases.add(run(level, "panda_struck", meadow, List.of(new Beast(panda, new Vec3(.5, 64, .5), 0, 339L, 0, Map.of("genes", "normal,normal")),
        new Beast(panda, new Vec3(-4.5, 64, 3.5), 0, 340L, 0, Map.of("genes", "aggressive,normal")),
        new Beast(panda, new Vec3(-4.5, 64, -3.5), 0, 341L, 0, Map.of("genes", "playful,normal"))), at(4.5, 4.5, "survival", null),
        List.of(new Act(20, 0, "hit", 0, 1.0F)), 600));
    cases.add(run(level, "panda_angry", meadow, List.of(new Beast(panda, new Vec3(.5, 64, .5), 0, 342L, 0, Map.of("genes", "aggressive,aggressive"))),
        at(4.5, 4.5, "survival", "minecraft:bamboo"), List.of(new Act(20, 0, "hit", 0, 1.0F), new Act(300, 0, "hand", 0)), 600));
    // They breed among bamboo, and grumble without.
    var bamboo = net.minecraft.world.level.block.Blocks.BAMBOO.defaultBlockState();
    var grove = new ArrayList<>(meadow);
    for (int y = 64; y < 67; y++) for (int x = 3; x <= 7; x += 2) grove.add(block(x, y, -2, bamboo));
    var pair = List.of(new Beast(panda, new Vec3(.5, 64, .5), 0, 343L, 0, Map.of("genes", "playful,lazy")),
        new Beast(panda, new Vec3(5.5, 64, 3.5), 180, 344L, 0, Map.of("genes", "worried,brown")));
    cases.add(run(level, "panda_breed", grove, pair, away, List.of(new Act(0, 0, "love"), new Act(0, 1, "love")), 400));
    cases.add(run(level, "panda_unhappy", meadow, pair, at(6.5, 6.5, "survival", null), List.of(new Act(0, 0, "love"), new Act(0, 1, "love")), 700));
  }

  /** Polar bears (VMC-043i): cubs and those who come near them, blows, foxes and water. */
  static void bears(Farm level, List<MobAiOracle.Block> meadow, JsonArray cases) throws Exception {
    var bear = "minecraft:polar_bear";
    var none = List.<Lead>of();
    var still = Map.<String, Object>of("no_ai", true);
    var away = at(10.5, 10.5, "creative", null);
    cases.add(run(level, "bear_wander", meadow, List.of(new Beast(bear, new Vec3(.5, 64, .5), 0, 400L), new Beast(bear, new Vec3(-4.5, 64, 2.5), 0, 401L, -24000, Map.of())),
        away, List.of(), 1000));
    // With a cub near it turns on a player; without it lets one be.
    cases.add(run(level, "bear_cub", meadow, List.of(new Beast(bear, new Vec3(.5, 64, .5), 0, 402L), new Beast(bear, new Vec3(-4.5, 64, 2.5), 0, 403L, -24000, Map.of())),
        at(7.5, 3.5, "survival", null), List.of(), 600));
    cases.add(run(level, "bear_alone", meadow, List.of(new Beast(bear, new Vec3(.5, 64, .5), 0, 404L)), at(6.5, 3.5, "survival", null),
        List.of(new Act(100, 0, "hit", 0, 1.0F)), none, List.of(new Walk(0, 300, 340, new Vec3(0.12, 0, 0))), 1000));
    // A cub struck calls the grown ones.
    cases.add(run(level, "bear_cub_struck", meadow, List.of(new Beast(bear, new Vec3(.5, 64, .5), 0, 405L, -24000, Map.of()), new Beast(bear, new Vec3(-7.5, 64, 2.5), 0, 406L)),
        at(4.5, 4.5, "creative", null), List.of(new Act(20, 0, "hit", 0, 1.0F)), 500));
    cases.add(run(level, "bear_fox", meadow, List.of(new Beast(bear, new Vec3(.5, 64, .5), 0, 407L), new Beast("minecraft:fox", new Vec3(6.5, 64, 3.5), 0, 408L, 0, still)),
        away, List.of(), 600));
    var lake = new ArrayList<MobAiOracle.Block>();
    for (var b : meadow) if (Math.abs(b.x()) > 6 || Math.abs(b.z()) > 6) lake.add(b);
    for (int x = -6; x <= 6; x++) for (int z = -6; z <= 6; z++) {
      for (int y = 61; y <= 63; y++) lake.add(block(x, y, z, net.minecraft.world.level.block.Blocks.WATER.defaultBlockState()));
      lake.add(block(x, 60, z, net.minecraft.world.level.block.Blocks.STONE.defaultBlockState()));
    }
    cases.add(run(level, "bear_swim", lake, List.of(new Beast(bear, new Vec3(.5, 62.5, .5), 0, 409L), new Beast(bear, new Vec3(-2.5, 62.5, 2.5), 0, 410L, -24000, Map.of())),
        away, List.of(), 1000));
  }

  /** Wolves (VMC-043g): wild ones, and those with an owner. */
  static void wolves(Farm level, List<MobAiOracle.Block> meadow, List<MobAiOracle.Stand> creative, JsonArray cases) throws Exception {
    var wolf = "minecraft:wolf";
    var none = List.<Lead>of();
    // Who owns them stands in the middle.
    var owner = List.of(new MobAiOracle.Stand(new Vec3(4.5, 64, 4.5), "survival", null));
    var still = Map.<String, Object>of("no_ai", true);
    // Wild: a wolf and a pup wander; one hunts a sheep; two turn on who
    // struck one of them, until their anger ends; one flees a llama now and
    // then; one begs of a player with a bone.
    cases.add(run(level, "wolf_wander", meadow, List.of(new Beast(wolf, new Vec3(.5, 64, .5), 0, 50L),
        new Beast(wolf, new Vec3(-4.5, 64, 2.5), 0, 51L, -24000, Map.of("variant", "minecraft:woods"))), creative, List.of(), 600));
    cases.add(run(level, "wolf_hunt", meadow, List.of(new Beast(wolf, new Vec3(.5, 64, .5), 0, 52L),
        new Beast("minecraft:sheep", new Vec3(7.5, 64, 3.5), 0, 53L, 0, still)), creative, List.of(), 600));
    cases.add(run(level, "wolf_anger", meadow, List.of(new Beast(wolf, new Vec3(.5, 64, .5), 0, 54L),
        new Beast(wolf, new Vec3(-5.5, 64, -3.5), 0, 55L)),
        List.of(new MobAiOracle.Stand(new Vec3(4.5, 64, 4.5), "survival", "minecraft:bone")),
        List.of(new Act(5, 0, "hit", 0, 1.0F), new Act(50, 0, "hand", 0)), 1000));
    cases.add(run(level, "wolf_llama", meadow, List.of(new Beast(wolf, new Vec3(.5, 64, .5), 0, 56L),
        new Beast("minecraft:llama", new Vec3(4.5, 64, 2.5), 0, 57L, 0, still)), creative, List.of(), 400));
    cases.add(run(level, "wolf_beg", meadow, List.of(new Beast(wolf, new Vec3(.5, 64, .5), 0, 58L)),
        List.of(new MobAiOracle.Stand(new Vec3(4.5, 64, 2.5), "survival", "minecraft:bone")), List.of(), 400));
    // Bones until one tames it; the next hands make it stand and sit.
    var bones = new ArrayList<Act>();
    for (int i = 0; i < 12; i++) bones.add(new Act(10 + i * 25, 0, "hand", 0));
    cases.add(run(level, "wolf_bones", meadow, List.of(new Beast(wolf, new Vec3(.5, 64, .5), 0, 59L)),
        List.of(new MobAiOracle.Stand(new Vec3(4.5, 64, 2.5), "creative", "minecraft:bone")), bones, 400));
    // Tame: it follows its owner's walk, then teleports to where it went.
    cases.add(run(level, "wolf_follow", meadow, List.of(new Beast(wolf, new Vec3(.5, 64, .5), 0, 60L, 0, Map.of("owner", 0, "collar", 5))),
        List.of(new MobAiOracle.Stand(new Vec3(-2.5, 64, 0.5), "survival", null)), List.of(), none,
        List.of(new Walk(0, 40, 90, new Vec3(0.28, 0, 0)), new Walk(0, 200, 201, new Vec3(-22, 0, 4)), new Walk(0, 300, 301, new Vec3(20, 0, -9))), 600));
    // It sits while told to, and stands up when its owner is struck near it.
    cases.add(run(level, "wolf_sit", meadow, List.of(new Beast(wolf, new Vec3(.5, 64, .5), 0, 61L, 0, Map.of("owner", 0, "ordered", true)),
        new Beast("minecraft:cow", new Vec3(8.5, 64, 5.5), 0, 62L, 0, still)), owner,
        List.of(new Act(60, 0, "hand", 0), new Act(100, 0, "hand", 0), new Act(150, 1, "hurt_by", 0)), 400));
    // It joins its owner's fights: what hurt it, what it hurt, any skeleton.
    cases.add(run(level, "wolf_defend", meadow, List.of(new Beast(wolf, new Vec3(.5, 64, .5), 0, 63L, 0, Map.of("owner", 0)),
        new Beast("minecraft:cow", new Vec3(8.5, 64, 5.5), 0, 64L, 0, still)), owner, List.of(new Act(20, 1, "hurt_by", 0)), 400));
    cases.add(run(level, "wolf_join", meadow, List.of(new Beast(wolf, new Vec3(.5, 64, .5), 0, 65L, 0, Map.of("owner", 0)),
        new Beast("minecraft:pig", new Vec3(-6.5, 64, 5.5), 0, 66L, 0, still)), owner, List.of(new Act(20, 1, "hurt", 0)), 400));
    cases.add(run(level, "wolf_skeleton", meadow, List.of(new Beast(wolf, new Vec3(.5, 64, .5), 0, 67L, 0, Map.of("owner", 0)),
        new Beast("minecraft:skeleton", new Vec3(-6.5, 64, 5.5), 0, 68L, 0, still)), owner, List.of(), 400));
    // Another player strikes an armoured wolf that sits: it stands up and
    // its owner's other wolf comes to help, a stranger's does not.
    cases.add(run(level, "wolf_struck", meadow, List.of(new Beast(wolf, new Vec3(.5, 64, .5), 0, 69L, 0, Map.of("owner", 0, "ordered", true, "armor", 2)),
        new Beast(wolf, new Vec3(-5.5, 64, -3.5), 0, 70L, 0, Map.of("owner", 0)), new Beast(wolf, new Vec3(5.5, 64, -3.5), 0, 71L)),
        List.of(owner.get(0), new MobAiOracle.Stand(new Vec3(-2.5, 64, 6.5), "survival", null)),
        List.of(new Act(20, 0, "hit", 1, 3.0F), new Act(60, 0, "hit", 1, 5.0F)), 300));
    // Out of a pond, it shakes itself dry.
    var pond = new ArrayList<MobAiOracle.Block>();
    for (var b : meadow) if (Math.abs(b.x()) > 2 || Math.abs(b.z()) > 2) pond.add(b);
    for (int x = -2; x <= 2; x++) for (int z = -2; z <= 2; z++) {
      pond.add(new MobAiOracle.Block(x, 63, z, net.minecraft.world.level.block.Blocks.WATER.defaultBlockState()));
      pond.add(new MobAiOracle.Block(x, 62, z, net.minecraft.world.level.block.Blocks.STONE.defaultBlockState()));
    }
    cases.add(run(level, "wolf_shake", pond, List.of(new Beast(wolf, new Vec3(.5, 63, .5), 0, 72L)), creative, List.of(), 500));
    // Two tame wolves in love breed: the pup is their owner's.
    cases.add(run(level, "wolf_breed", meadow, List.of(new Beast(wolf, new Vec3(.5, 64, .5), 0, 73L, 0, Map.of("owner", 0, "collar", 14)),
        new Beast(wolf, new Vec3(5.5, 64, 3.5), 180, 74L, 0, Map.of("owner", 0, "collar", 11, "variant", "minecraft:snowy"))), owner,
        List.of(new Act(0, 0, "love"), new Act(0, 1, "love")), 250));
  }

  /**
   * The animals' loot tables with real animals as the entity: deaths (on
   * fire or not; sheep of each colour, sheared or not; each rabbit type and
   * mooshroom colour), shearing a sheep or mooshroom, a hen laying; each
   * with a seed: the items.
   */
  static JsonArray drops(Farm level) throws Exception {
    var out = new JsonArray();
    var pick = new java.util.Random(77L);
    var ops = level.registryAccess().createSerializationContext(com.mojang.serialization.JsonOps.INSTANCE);
    var temperatures = List.of("minecraft:cold", "minecraft:temperate", "minecraft:warm");
    for (int n = 0; n < 60 * ANIMALS.size(); n++) {
      level.entities.clear(); level.ids = 0;
      var type = ANIMALS.get(n % ANIMALS.size());
      // Every sixth of a type is no death.
      boolean other = n / ANIMALS.size() % 6 == 0;
      var d = new HashMap<String, Object>();
      switch (type) {
        case "minecraft:sheep" -> { d.put("color", pick.nextInt(16)); d.put("sheared", pick.nextInt(3) == 0); }
        case "minecraft:mooshroom" -> d.put("type", pick.nextBoolean() ? "brown" : "red");
        case "minecraft:rabbit" -> d.put("type", pick.nextInt(6));
        default -> {}
      }
      var m = MobAiOracle.mob(type, level);
      setup(m, new Beast(type, Vec3.ZERO, 0, 0, 0, d));
      if (m instanceof net.minecraft.world.entity.animal.chicken.Chicken c)
        c.setVariant(level.reloadable.lookupOrThrow(Registries.CHICKEN_VARIANT)
            .getOrThrow(ResourceKey.create(Registries.CHICKEN_VARIANT, Identifier.parse(temperatures.get(pick.nextInt(3))))));
      var at = new Vec3(pick.nextInt(201) - 100.5, 64, pick.nextInt(201) - 100.5);
      m.snapTo(at.x, at.y, at.z, 0, 0);
      boolean fire = pick.nextInt(3) == 0;
      if (fire) m.setRemainingFireTicks(100);
      String kind; String table;
      if (type.equals("minecraft:chicken") && other) { kind = "gift"; table = "minecraft:gameplay/chicken_lay"; }
      else if (type.equals("minecraft:sheep") && other) { kind = "shearing"; table = "minecraft:shearing/sheep"; }
      else if (type.equals("minecraft:mooshroom") && other) { kind = "shearing"; table = "minecraft:shearing/mooshroom"; }
      else { kind = "death"; table = m.getLootTable().orElseThrow().identifier().toString(); }
      var builder = new net.minecraft.world.level.storage.loot.LootParams.Builder(level)
          .withParameter(net.minecraft.world.level.storage.loot.parameters.LootContextParams.THIS_ENTITY, m)
          .withParameter(net.minecraft.world.level.storage.loot.parameters.LootContextParams.ORIGIN, at);
      var params = switch (kind) {
        case "gift" -> builder.create(net.minecraft.world.level.storage.loot.parameters.LootContextParamSets.GIFT);
        case "shearing" -> builder.withParameter(net.minecraft.world.level.storage.loot.parameters.LootContextParams.TOOL,
            new ItemStack(net.minecraft.world.item.Items.SHEARS)).create(net.minecraft.world.level.storage.loot.parameters.LootContextParamSets.SHEARING);
        default -> builder.withParameter(net.minecraft.world.level.storage.loot.parameters.LootContextParams.DAMAGE_SOURCE, level.damageSources().generic())
            .create(net.minecraft.world.level.storage.loot.parameters.LootContextParamSets.ENTITY);
      };
      long seed = pick.nextLong();
      var lootTable = level.tables.getOrThrow(ResourceKey.create(Registries.LOOT_TABLE, Identifier.parse(table))).value();
      var items = new JsonArray();
      for (var stack : lootTable.getRandomItems(params, seed)) if (!stack.isEmpty()) items.add(ItemStack.CODEC.encodeStart(ops, stack).getOrThrow());
      var o = new JsonObject(); o.addProperty("type", type); o.addProperty("table", table); o.addProperty("seed", seed);
      o.add("position", MobAiOracle.bits(at)); o.addProperty("on_fire", fire); o.add("data", data(m)); o.add("items", items);
      out.add(o);
    }
    return out;
  }

  /**
   * `finalizeSpawn` of fresh animals of each type in biomes of each climate
   * (and the rabbits' snowy and desert ones), with seeded level and mob
   * randoms: the data it gave, the follow range bonus, handedness and both
   * randoms after.
   */
  static JsonArray spawns(Farm level) throws Exception {
    var out = new JsonArray(); level.time = 0;
    var biomes = List.of("minecraft:plains", "minecraft:snowy_plains", "minecraft:desert", "minecraft:jungle", "minecraft:taiga",
        "minecraft:mushroom_fields", "minecraft:snowy_taiga", "minecraft:savanna");
    var seedField = MobAiOracle.field(net.minecraft.world.level.levelgen.LegacyRandomSource.class, "seed");
    var levelRandom = net.minecraft.util.RandomSource.create(7L);
    MobAiOracle.unsafe.putObject(level, MobAiOracle.unsafe.objectFieldOffset(net.minecraft.world.level.Level.class.getDeclaredField("random")), levelRandom);
    var pick = new java.util.Random(43L);
    var difficulty = new net.minecraft.world.DifficultyInstance(net.minecraft.world.Difficulty.NORMAL, 0L, 0L, 0.0F);
    // A wolf's variants by biome (VMC-043g).
    var wolfBiomes = List.of("minecraft:forest", "minecraft:grove", "minecraft:wooded_badlands", "minecraft:old_growth_pine_taiga",
        "minecraft:old_growth_spruce_taiga", "minecraft:sparse_jungle", "minecraft:savanna_plateau");
    for (var type : ANIMALS) for (var biome : type.equals("minecraft:wolf")
        ? java.util.stream.Stream.concat(biomes.stream(), wolfBiomes.stream()).toList()
        // Where a zombie nautilus wears coral (VMC-046d3).
        : type.equals("minecraft:zombie_nautilus") ? List.of("minecraft:ocean", "minecraft:warm_ocean") : biomes) for (int n = 0; n < 8; n++) {
      level.entities.clear(); level.added = new ArrayList<>(); level.ids = 0;
      level.biome = type.equals("minecraft:wolf") ? level.named(biome)
          : level.biomes.getOrThrow(ResourceKey.create(Registries.BIOME, Identifier.parse(biome)));
      var m = MobAiOracle.mob(type, level);
      long levelSeed = pick.nextLong(), mobSeed = pick.nextLong();
      levelRandom.setSeed(levelSeed); m.getRandom().setSeed(mobSeed);
      m.snapTo(.5, 64, .5, 0, 0);
      level.entities.add(m);
      m.finalizeSpawn(level, difficulty, EntitySpawnReason.NATURAL, null);
      var o = new JsonObject(); o.addProperty("type", type); o.addProperty("biome", biome);
      o.addProperty("level_seed", levelSeed); o.addProperty("mob_seed", mobSeed);
      o.add("data", data(m)); o.addProperty("sound_variant", soundVariant(m));
      var follow = m.getAttribute(net.minecraft.world.entity.ai.attributes.Attributes.FOLLOW_RANGE)
          .getModifier(Identifier.withDefaultNamespace("random_spawn_bonus"));
      o.addProperty("follow_bonus", follow == null ? null : MobAiOracle.bits(follow.amount()));
      o.addProperty("left_handed", m.isLeftHanded());
      o.addProperty("level_seed_after", ((java.util.concurrent.atomic.AtomicLong)seedField.get(levelRandom)).get());
      o.addProperty("mob_seed_after", seedOf(seedField, m));
      out.add(o);
    }
    return out;
  }

  static String soundVariant(Mob m) throws Exception {
    if (!(m instanceof net.minecraft.world.entity.animal.cow.Cow || m instanceof net.minecraft.world.entity.animal.pig.Pig
        || m instanceof net.minecraft.world.entity.animal.chicken.Chicken || m instanceof net.minecraft.world.entity.animal.feline.Cat
        || m instanceof net.minecraft.world.entity.animal.wolf.Wolf)) return null;
    var c = m instanceof net.minecraft.world.entity.animal.cow.Cow ? net.minecraft.world.entity.animal.cow.Cow.class
        : m instanceof net.minecraft.world.entity.animal.pig.Pig ? net.minecraft.world.entity.animal.pig.Pig.class
        : m instanceof net.minecraft.world.entity.animal.feline.Cat ? net.minecraft.world.entity.animal.feline.Cat.class
        : m instanceof net.minecraft.world.entity.animal.wolf.Wolf ? net.minecraft.world.entity.animal.wolf.Wolf.class
        : net.minecraft.world.entity.animal.chicken.Chicken.class;
    var get = c.getDeclaredMethod("getSoundVariant"); get.setAccessible(true);
    return ((Holder<?>)get.invoke(m)).unwrapKey().orElseThrow().identifier().toString();
  }

  /**
   * Breedings on their own (`spawnChildFromBreeding`) of pairs of each
   * animal with seeded randoms and varied colours, types and variants: the
   * child's data, the orb, what is left of the parents, and both randoms.
   */
  static JsonArray breeding(Farm level) throws Exception {
    var out = new JsonArray();
    var seedField = MobAiOracle.field(net.minecraft.world.level.levelgen.LegacyRandomSource.class, "seed");
    var levelRandom = net.minecraft.util.RandomSource.create(7L);
    MobAiOracle.unsafe.putObject(level, MobAiOracle.unsafe.objectFieldOffset(net.minecraft.world.level.Level.class.getDeclaredField("random")), levelRandom);
    var temperatures = List.of("minecraft:cold", "minecraft:temperate", "minecraft:warm");
    var owner = new MobAiOracle.Fighter(level, 1, net.minecraft.world.level.GameType.SURVIVAL);
    // Turtles and sniffers breed an egg, never a child (`TurtleBreedGoal`; a
    // sniffer pair is SnifferOracle's), a fox a kit its own way
    // (`FoxBreedGoal`), a parrot, a camel husk and a happy ghast do not breed, and a frog has no young (its
    // breeding is BrainAnimalOracle's).
    var childless = Set.of("minecraft:turtle", "minecraft:sniffer", "minecraft:parrot", "minecraft:fox", "minecraft:frog", "minecraft:camel_husk",
        "minecraft:zombie_nautilus", "minecraft:happy_ghast");
    for (var type : ANIMALS) for (int n = 0; n < 40 && !childless.contains(type); n++) {
      level.entities.clear(); level.added = new ArrayList<>(); level.ids = 0;
      var pick = new java.util.Random(n * 7919L + type.hashCode());
      var pair = new ArrayList<Mob>();
      for (int i = 0; i < 2; i++) {
        // Every other horse meets a donkey, and the other way round.
        var kind = i == 0 || n % 2 == 0 ? type : type.equals("minecraft:horse") ? "minecraft:donkey"
            : type.equals("minecraft:donkey") ? "minecraft:horse" : type;
        var m = MobAiOracle.mob(kind, level);
        var d = new HashMap<String, Object>();
        if (EquineOracle.TYPES.contains(kind)) d.putAll(EquineOracle.parent(kind, pick));
        switch (type) {
          case "minecraft:sheep" -> d.put("color", pick.nextInt(16));
          case "minecraft:mooshroom" -> d.put("type", pick.nextInt(3) == 0 ? "brown" : "red");
          case "minecraft:rabbit" -> d.put("type", pick.nextInt(6));
          case "minecraft:cat" -> {
            if (n % 2 == 0) d.put("owner", 0);
            d.put("collar", pick.nextInt(16));
            d.put("variant", CATS.get(pick.nextInt(CATS.size())));
          }
          // Every other pair has an owner.
          case "minecraft:wolf" -> {
            if (n % 2 == 0) d.put("owner", 0);
            d.put("collar", pick.nextInt(16));
            d.put("variant", WOLVES.get(pick.nextInt(WOLVES.size())));
          }
          case "minecraft:panda" -> d.put("genes", gene(pick) + "," + gene(pick));
          default -> {}
        }
        setup(m, new Beast(type, Vec3.ZERO, 0, 0, 0, d), List.of(owner));
        if (m instanceof net.minecraft.world.entity.animal.cow.Cow c) c.setVariant(variant(level, Registries.COW_VARIANT, temperatures.get(pick.nextInt(3))));
        if (m instanceof net.minecraft.world.entity.animal.pig.Pig c) {
          var set = net.minecraft.world.entity.animal.pig.Pig.class.getDeclaredMethod("setVariant", Holder.class); set.setAccessible(true);
          set.invoke(c, variant(level, Registries.PIG_VARIANT, temperatures.get(pick.nextInt(3))));
        }
        if (m instanceof net.minecraft.world.entity.animal.chicken.Chicken c) c.setVariant(variant(level, Registries.CHICKEN_VARIANT, temperatures.get(pick.nextInt(3))));
        m.snapTo(i * 1.5 + .5, 64, .5, 0, 0);
        ((Animal)m).setInLove(null);
        pair.add(m); level.entities.add(m);
      }
      var parent = (Animal)pair.get(0); var partner = (Animal)pair.get(1);
      parent.getRandom().setSeed(pick.nextLong()); levelRandom.setSeed(pick.nextLong());
      var o = new JsonObject(); o.addProperty("type", type);
      o.add("parent", data(parent)); o.add("partner", data(partner));
      o.addProperty("partner_type", BuiltInRegistries.ENTITY_TYPE.getKey(partner.getType()).toString());
      o.addProperty("seed", seedOf(seedField, parent)); o.addProperty("level_seed", ((java.util.concurrent.atomic.AtomicLong)seedField.get(levelRandom)).get());
      parent.spawnChildFromBreeding(level, partner);
      o.addProperty("seed_after", seedOf(seedField, parent)); o.addProperty("level_seed_after", ((java.util.concurrent.atomic.AtomicLong)seedField.get(levelRandom)).get());
      o.add("parent_after", data(parent)); o.add("partner_after", data(partner));
      for (var e : level.added) {
        if (e instanceof Mob m) { o.add("child", data(m)); o.addProperty("child_type", BuiltInRegistries.ENTITY_TYPE.getKey(m.getType()).toString()); o.addProperty("child_sounds", m instanceof TamableAnimal ? soundVariant(m) : null); }
        if (e instanceof net.minecraft.world.entity.ExperienceOrb orb) o.addProperty("orb", orb.getValue());
      }
      out.add(o);
    }
    return out;
  }

  static String gene(java.util.Random pick) {
    var genes = net.minecraft.world.entity.animal.panda.Panda.Gene.values();
    return genes[pick.nextInt(genes.length)].getSerializedName();
  }

  @SuppressWarnings("unchecked")
  static <T> Holder<T> variant(Farm level, ResourceKey<? extends Registry<T>> registry, String name) {
    return level.registryAccess().lookupOrThrow(registry).getOrThrow(ResourceKey.create(registry, Identifier.parse(name)));
  }

  /** A level of the pinned server's registries and tags. */
  @SuppressWarnings({"unchecked", "rawtypes"})
  static Farm farm(HolderLookup.Provider lookup) throws Exception {
    MobAiOracle.unsafe = (sun.misc.Unsafe)MobAiOracle.field(sun.misc.Unsafe.class, "theUnsafe").get(null);
    var registries = new ArrayList<Registry<?>>();
    var damage = MobAiOracle.registry(Registries.DAMAGE_TYPE, lookup);
    registries.add(damage);
    for (var key : List.of(Registries.ENCHANTMENT, Registries.PIG_VARIANT, Registries.PIG_SOUND_VARIANT, Registries.COW_VARIANT,
        Registries.COW_SOUND_VARIANT, Registries.CHICKEN_VARIANT, Registries.CHICKEN_SOUND_VARIANT, Registries.CAT_VARIANT,
        Registries.CAT_SOUND_VARIANT, Registries.WOLF_VARIANT, Registries.WOLF_SOUND_VARIANT, Registries.FROG_VARIANT, Registries.ZOMBIE_NAUTILUS_VARIANT, Registries.SULFUR_CUBE_ARCHETYPE))
      registries.add(MobAiOracle.registry((ResourceKey)key, lookup));
    // What a skeleton trap's riders hold is enchanted by a random of their own, which no trace can follow: not at all here.
    var providers = new net.minecraft.core.MappedRegistry<net.minecraft.world.item.enchantment.providers.EnchantmentProvider>(Registries.ENCHANTMENT_PROVIDER, com.mojang.serialization.Lifecycle.stable());
    providers.register(net.minecraft.world.item.enchantment.providers.VanillaEnchantmentProviders.MOB_SPAWN_EQUIPMENT, new net.minecraft.world.item.enchantment.providers.EnchantmentProvider() {
      public void enchant(ItemStack stack, net.minecraft.world.item.enchantment.ItemEnchantments.Mutable enchantments, net.minecraft.util.RandomSource random, net.minecraft.world.DifficultyInstance difficulty) {}
      public com.mojang.serialization.MapCodec<? extends net.minecraft.world.item.enchantment.providers.EnchantmentProvider> codec() { throw new UnsupportedOperationException(); }
    }, net.minecraft.core.RegistrationInfo.BUILT_IN);
    registries.add(providers.freeze());
    BuiltInRegistries.REGISTRY.forEach(r -> registries.add(r));
    try (var resources = new net.minecraft.server.packs.resources.MultiPackResourceManager(net.minecraft.server.packs.PackType.SERVER_DATA,
        List.of(net.minecraft.server.packs.repository.ServerPacksSource.createVanillaPackSource().fullResources()))) {
      MobAiOracle.bind(resources, BuiltInRegistries.BLOCK);
      MobAiOracle.bind(resources, BuiltInRegistries.FLUID);
      MobAiOracle.bind(resources, BuiltInRegistries.ENTITY_TYPE);
      MobAiOracle.bind(resources, BuiltInRegistries.ITEM);
      MobAiOracle.bind(resources, damage);
    }
    var access = new RegistryAccess.ImmutableRegistryAccess(registries).freeze();
    var level = MobAiOracle.probe(Farm.class, lookup, access, null);
    level.sources = new DamageSources(access); level.open = Set.of(); level.lying = List.of();
    return level;
  }

  /** What `cases` reads besides: recipes, loot tables, and the biomes with their tags. */
  @SuppressWarnings({"unchecked", "rawtypes"})
  static void furnish(Farm level, HolderLookup.Provider lookup) throws Exception {
    var reloadable = reloadable();
    level.recipes = new net.minecraft.world.item.crafting.RecipeManager(reloadable);
    level.tables = reloadable.lookupOrThrow(Registries.LOOT_TABLE);
    level.reloadable = reloadable;
    level.lookup = lookup;
    level.biomes = MobAiOracle.registry(Registries.BIOME, lookup);
    try (var resources = new net.minecraft.server.packs.resources.MultiPackResourceManager(net.minecraft.server.packs.PackType.SERVER_DATA,
        List.of(net.minecraft.server.packs.repository.ServerPacksSource.createVanillaPackSource().fullResources()))) {
      MobAiOracle.bind(resources, level.biomes);
    }
    level.biome = level.biomes.getOrThrow(net.minecraft.world.level.biome.Biomes.PLAINS);
    level.server.registries = new net.minecraft.server.ReloadableServerRegistries.Holder(reloadable);
  }

  static HolderLookup.Provider boot() {
    SharedConstants.tryDetectVersion(); Bootstrap.bootStrap();
    var lookup = VanillaRegistries.createWorldLookup();
    BuiltInRegistries.DATA_COMPONENT_INITIALIZERS.build(lookup).forEach(p -> p.apply());
    return lookup;
  }

  /**
   * Goat horn instruments (VMC-043k2): each one's sound, range and use time in
   * ticks, the horns a plain and a screaming goat drop, in their tags' order,
   * and the one a goat horn has by itself.
   */
  static JsonObject instruments(HolderLookup.Provider lookup) throws Exception {
    var out = new JsonObject(); out.addProperty("version", "26.3");
    out.addProperty("server_sha1", "33680f5f2ac32864d6d7cf5e56a705fdb3e05f4c");
    var registry = MobAiOracle.instruments(lookup);
    var all = new JsonObject();
    registry.listElements().sorted(Comparator.comparing(h -> h.key().identifier().toString())).forEach(h -> {
      var i = h.value(); var row = new JsonObject();
      row.addProperty("sound", i.soundEvent().value().location().toString()); row.addProperty("range", i.range());
      row.addProperty("ticks", net.minecraft.util.Mth.floor(i.useDuration() * 20.0F));
      if (i.durabilityDamage() != 0) throw new AssertionError("a horn wears out: " + h.key());
      all.add(h.key().identifier().toString(), row);
    });
    out.add("instruments", all);
    for (var tag : List.of(net.minecraft.tags.InstrumentTags.REGULAR_GOAT_HORNS, net.minecraft.tags.InstrumentTags.SCREAMING_GOAT_HORNS)) {
      var names = new JsonArray();
      registry.getOrThrow(tag).forEach(h -> names.add(h.unwrapKey().orElseThrow().identifier().toString()));
      if (names.isEmpty()) throw new AssertionError("no instruments in " + tag);
      out.add(tag == net.minecraft.tags.InstrumentTags.REGULAR_GOAT_HORNS ? "regular" : "screaming", names);
    }
    var own = new ItemStack(net.minecraft.world.item.Items.GOAT_HORN).get(net.minecraft.core.component.DataComponents.INSTRUMENT);
    out.addProperty("default", own.instrument().unwrapKey().orElseThrow().identifier().toString());
    return out;
  }

  public static void main(String[] args) throws Exception {
    var lookup = boot();
    if (args[0].equals("instruments")) {
      MobAiOracle.unsafe = (sun.misc.Unsafe)MobAiOracle.field(sun.misc.Unsafe.class, "theUnsafe").get(null);
      Files.writeString(java.nio.file.Path.of(args[1]), new GsonBuilder().setPrettyPrinting().disableHtmlEscaping().create().toJson(instruments(lookup)) + "\n");
      System.out.println("PASS: goat horn instruments written");
      return;
    }
    var level = farm(lookup);
    if (args[0].equals("facts")) {
      try (var resources = new net.minecraft.server.packs.resources.MultiPackResourceManager(net.minecraft.server.packs.PackType.SERVER_DATA,
          List.of(net.minecraft.server.packs.repository.ServerPacksSource.createVanillaPackSource().fullResources()))) {
        Files.writeString(java.nio.file.Path.of(args[1]), new GsonBuilder().setPrettyPrinting().disableHtmlEscaping().serializeNulls().create().toJson(facts(lookup, level, resources)) + "\n");
      }
      System.out.println("PASS: animal facts written");
      return;
    }
    if (args[0].equals("cases")) {
      furnish(level, lookup);
      var out = cases(level);
      Files.writeString(java.nio.file.Path.of(args[1]), new GsonBuilder().disableHtmlEscaping().serializeNulls().create().toJson(out));
      System.out.println("PASS: " + out.getAsJsonArray("cases").size() + " vanilla animal traces (wandering, grazing, hopping, breeding, growing).");
      return;
    }
    throw new IllegalArgumentException("usage: AnimalOracle facts|instruments|cases OUT.json");
  }
}
