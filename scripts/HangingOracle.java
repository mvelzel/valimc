import com.google.gson.*;
import io.netty.buffer.Unpooled;
import java.nio.file.*;
import java.util.*;
import java.util.function.Predicate;
import net.minecraft.core.*;
import net.minecraft.core.component.*;
import net.minecraft.core.registries.*;
import net.minecraft.nbt.*;
import net.minecraft.network.RegistryFriendlyByteBuf;
import net.minecraft.network.chat.Component;
import net.minecraft.network.protocol.game.*;
import net.minecraft.resources.*;
import net.minecraft.sounds.*;
import net.minecraft.util.ProblemReporter;
import net.minecraft.world.InteractionHand;
import net.minecraft.world.damagesource.*;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.decoration.*;
import net.minecraft.world.entity.decoration.painting.*;
import net.minecraft.world.entity.item.ItemEntity;
import net.minecraft.world.entity.player.Player;
import net.minecraft.world.item.*;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.block.state.properties.*;
import net.minecraft.world.level.gamerules.GameRules;
import net.minecraft.world.level.storage.*;
import net.minecraft.world.phys.*;

/**
 * Paintings and item frames (VMC-051c1).
 *
 * `facts OUT`: every painting variant's size, `placeable` or not, in tag order.
 * `cases OUT`: boxes of every variant and facing (`boxes`), which entities a
 * varied wall holds (`walls`), entity data loaded and saved with the packets a
 * client gets (`saves`), what hits do (`hits`) and what uses do (`uses`).
 */
public class HangingOracle {
  static RegistryAccess registries;
  static Wall level;
  // The level `boot` makes: `CushionOracle` has one that records more.
  static Class<? extends Wall> wall = Wall.class;

  /** A level whose sounds, drops and comparator updates are the scene's record. */
  static class Wall extends AnimalOracle.Farm {
    JsonArray log;
    public <T extends Entity> boolean hasEntities(net.minecraft.world.level.entity.EntityTypeTest<Entity, T> type, AABB box, Predicate<? super T> test) {
      for (var e : entities) {
        T t = type.tryCast(e);
        if (t != null && !e.isRemoved() && e.getBoundingBox().intersects(box) && test.test(t)) return true;
      }
      return false;
    }
    public void playSeededSound(Entity e, double x, double y, double z, Holder<SoundEvent> s, SoundSource c, float v, float p, long seed) {
      if (log == null) return;
      var o = new JsonObject(); o.addProperty("sound", s.value().location().toString()); o.addProperty("source", c.getName());
      o.addProperty("volume", v); o.addProperty("pitch", p); o.add("at", MobAiOracle.bits(new Vec3(x, y, z))); log.add(o);
    }
    public boolean addFreshEntity(Entity e) {
      if (log != null && e instanceof ItemEntity item) {
        var o = new JsonObject(); o.addProperty("item", hex(item.getItem())); o.add("at", MobAiOracle.bits(item.position())); log.add(o);
      }
      return true;
    }
    public void updateNeighbourForOutputSignal(BlockPos p, Block b) {
      if (log != null) { var o = new JsonObject(); o.add("signal", AnimalOracle.at(p)); log.add(o); }
    }
    public void broadcastEntityEvent(Entity e, byte event) {
      if (log != null) { var o = new JsonObject(); o.addProperty("event", event); log.add(o); }
    }
    public boolean mayInteract(Entity e, BlockPos p) { return true; }
  }

  static String hex(net.minecraft.network.FriendlyByteBuf buf) {
    byte[] bytes = new byte[buf.readableBytes()]; buf.readBytes(bytes); buf.release(); return HexFormat.of().formatHex(bytes);
  }
  static RegistryFriendlyByteBuf buffer() { return new RegistryFriendlyByteBuf(Unpooled.buffer(), registries); }
  static String hex(CompoundTag tag) { var b = buffer(); b.writeNbt(tag); return hex(b); }
  static String hex(ItemStack stack) { var b = buffer(); ItemStack.OPTIONAL_STREAM_CODEC.encode(b, stack); return hex(b); }

  static CompoundTag saved(Entity e) {
    var out = TagValueOutput.createWithContext(ProblemReporter.DISCARDING, registries);
    e.saveWithoutId(out); return out.buildResult();
  }
  static void load(Entity e, CompoundTag tag) { e.load(TagValueInput.create(ProblemReporter.DISCARDING, registries, tag)); }

  static JsonArray box(AABB b) {
    var a = new JsonArray();
    for (double d : new double[]{b.minX, b.minY, b.minZ, b.maxX, b.maxY, b.maxZ}) a.add(MobAiOracle.bits(d));
    return a;
  }

  static List<Holder.Reference<PaintingVariant>> variants() {
    return registries.lookupOrThrow(Registries.PAINTING_VARIANT).listElements().sorted(Comparator.comparing(h -> h.key().identifier().toString())).toList();
  }

  static JsonObject facts() {
    var out = new JsonObject(); var list = new JsonArray();
    var version = net.minecraft.SharedConstants.getCurrentVersion();
    out.addProperty("version", version.id()); out.addProperty("data_version", version.dataVersion().version());
    out.addProperty("protocol", version.protocolVersion());
    for (var v : variants()) {
      var o = new JsonObject(); o.addProperty("id", v.key().identifier().toString());
      o.addProperty("width", v.value().width()); o.addProperty("height", v.value().height());
      o.addProperty("placeable", v.is(net.minecraft.tags.PaintingVariantTags.PLACEABLE)); list.add(o);
    }
    out.add("paintings", list); return out;
  }

  static ItemFrame frame(boolean glow, BlockPos pos, Direction d) {
    return glow ? new GlowItemFrame(level, pos, d) : new ItemFrame(level, pos, d);
  }

  static JsonArray boxes() {
    var out = new JsonArray(); var at = new BlockPos(-3, 70, 12);
    for (var d : Direction.values()) {
      if (d.getAxis().isHorizontal()) for (var v : variants()) {
        var e = new Painting(level, at, d, v); out.add(boxed(e, v.key().identifier().toString(), d, at));
      }
      for (boolean map : new boolean[]{false, true}) {
        var f = frame(false, at, d);
        if (map) { var s = new ItemStack(Items.FILLED_MAP); s.set(DataComponents.MAP_ID, new net.minecraft.world.level.saveddata.maps.MapId(4)); f.setItem(s, false); }
        out.add(boxed(f, map ? "map" : "frame", d, at));
      }
    }
    return out;
  }

  static JsonObject boxed(HangingEntity e, String what, Direction d, BlockPos at) {
    var o = new JsonObject(); o.addProperty("what", what); o.addProperty("facing", d.getName()); o.add("cell", AnimalOracle.at(at));
    o.add("box", box(e.getBoundingBox())); o.add("position", MobAiOracle.bits(e.position()));
    o.addProperty("yaw", e.getYRot()); o.addProperty("pitch", e.getXRot());
    return o;
  }

  // What stands in the walls: mostly full blocks, with some of every kind of
  // support and collision.
  static List<BlockState> walled() { return List.of(Blocks.STONE.defaultBlockState(), Blocks.OAK_PLANKS.defaultBlockState(), Blocks.GLASS.defaultBlockState(),
      Blocks.AIR.defaultBlockState(), Blocks.OAK_SLAB.defaultBlockState(), Blocks.REPEATER.defaultBlockState(), Blocks.COMPARATOR.defaultBlockState(),
      Blocks.OAK_FENCE.defaultBlockState(), Blocks.CHEST.defaultBlockState(), Blocks.OAK_LEAVES.defaultBlockState(), Blocks.COBWEB.defaultBlockState(),
      Blocks.SNOW.defaultBlockState().setValue(SnowLayerBlock.LAYERS, 8), Blocks.OAK_SIGN.defaultBlockState(), Blocks.OAK_TRAPDOOR.defaultBlockState(),
      Blocks.WATER.defaultBlockState(), Blocks.CACTUS.defaultBlockState(), Blocks.STONE_PRESSURE_PLATE.defaultBlockState(), Blocks.OAK_DOOR.defaultBlockState()); }
  static List<BlockState> front() { return List.of(Blocks.STONE.defaultBlockState(), Blocks.TORCH.defaultBlockState(), Blocks.OAK_SLAB.defaultBlockState(),
      Blocks.SHORT_GRASS.defaultBlockState(), Blocks.WATER.defaultBlockState(), Blocks.LADDER.defaultBlockState(), Blocks.OAK_TRAPDOOR.defaultBlockState(),
      Blocks.SNOW.defaultBlockState(), Blocks.OAK_FENCE.defaultBlockState(), Blocks.IRON_BARS.defaultBlockState()); }

  static JsonArray walls() {
    var out = new JsonArray(); var pick = new Random(51);
    var variants = variants(); var WALL = walled(); var FRONT = front();
    for (int n = 0; n < 400; n++) {
      var d = Direction.values()[pick.nextInt(6)]; var at = new BlockPos(8, 70, 8); var back = d.getOpposite();
      level.blocks.clear(); level.entities.clear();
      var cells = new JsonArray(); int odd = 1 + pick.nextInt(n % 4 == 0 ? 3 : 30);
      for (int a = -3; a <= 3; a++) for (int b = -3; b <= 3; b++) {
        var wall = d.getAxis() == Direction.Axis.Y ? at.offset(a, 0, b) : at.relative(d.getClockWise(), a).above(b);
        put(cells, wall.relative(back), pick.nextInt(odd) == 0 && pick.nextInt(3) > 0 ? WALL.get(pick.nextInt(WALL.size())) : WALL.get(0));
        if (pick.nextInt(40) == 0 || (n % 5 == 0 && pick.nextInt(12) == 0)) put(cells, wall, FRONT.get(pick.nextInt(FRONT.size())));
      }
      var others = new JsonArray();
      for (int i = pick.nextInt(4); i > 0; i--) {
        var face = pick.nextInt(3) > 0 ? d : Direction.values()[pick.nextInt(6)];
        var cell = d.getAxis() == Direction.Axis.Y ? at.offset(pick.nextInt(5) - 2, 0, pick.nextInt(5) - 2)
            : at.relative(d.getClockWise(), pick.nextInt(5) - 2).above(pick.nextInt(5) - 2);
        var o = new JsonObject(); o.add("cell", AnimalOracle.at(cell)); o.addProperty("facing", face.getName());
        HangingEntity e;
        if (face.getAxis().isHorizontal() && pick.nextBoolean()) {
          var v = variants.get(pick.nextInt(variants.size())); e = new Painting(level, cell, face, v); o.addProperty("variant", v.key().identifier().toString());
        } else e = frame(pick.nextBoolean(), cell, face);
        o.addProperty("type", BuiltInRegistries.ENTITY_TYPE.getKey(e.getType()).toString());
        level.entities.add(e); others.add(o);
      }
      var row = new JsonObject(); row.add("cell", AnimalOracle.at(at)); row.addProperty("facing", d.getName());
      row.add("blocks", cells); row.add("others", others);
      row.addProperty("item_frame", frame(false, at, d).survives()); row.addProperty("glow_item_frame", frame(true, at, d).survives());
      if (d.getAxis().isHorizontal()) {
        var held = new JsonArray();
        for (var v : variants) if (new Painting(level, at, d, v).survives()) held.add(v.key().identifier().toString());
        row.add("paintings", held);
        var best = new TreeSet<String>(); 
        for (int i = 0; i < 200; i++) Painting.create(level, at, d).ifPresent(p -> best.add(p.getVariant().getRegisteredName()));
        var chosen = new JsonArray(); best.forEach(chosen::add); row.add("chosen", chosen);
      }
      out.add(row);
    }
    level.blocks.clear(); level.entities.clear();
    return out;
  }

  static void put(JsonArray cells, BlockPos p, BlockState s) {
    level.blocks.put(p.immutable(), s);
    var a = new JsonArray(); a.add(p.getX()); a.add(p.getY()); a.add(p.getZ()); a.add(Block.getId(s)); cells.add(a);
  }

  static JsonArray saves() {
    var out = new JsonArray();
    var sword = SpawnEggOracle.compound("id", "minecraft:diamond_sword", "count", 1, "components",
        SpawnEggOracle.compound("minecraft:custom_name", "Sharp", "minecraft:damage", 12));
    var at = SpawnEggOracle.ints(5, 70, -9);
    var pos = SpawnEggOracle.list(DoubleTag.valueOf(5.5), DoubleTag.valueOf(70.5), DoubleTag.valueOf(-8.5));
    var data = new LinkedHashMap<String, List<CompoundTag>>();
    var frames = new ArrayList<CompoundTag>();
    frames.add(SpawnEggOracle.compound("Pos", pos));
    for (int f = 0; f < 7; f++) frames.add(SpawnEggOracle.compound("Pos", pos, "block_pos", at, "Facing", (Tag)ByteTag.valueOf((byte)f), "ItemRotation", (Tag)ByteTag.valueOf((byte)(f * 3)),
        "Item", sword, "Invisible", f % 2 == 0, "Fixed", f % 3 == 0, "ItemDropChance", .25f * f));
    frames.add(SpawnEggOracle.compound("Pos", pos, "block_pos", SpawnEggOracle.ints(40, 70, 0), "Facing", (Tag)ByteTag.valueOf((byte)3), "CustomName", "Named", "Invulnerable", true));
    data.put("minecraft:item_frame", frames); data.put("minecraft:glow_item_frame", frames);
    var paintings = new ArrayList<CompoundTag>();
    paintings.add(SpawnEggOracle.compound("Pos", pos));
    int n = 0;
    for (var v : variants()) paintings.add(SpawnEggOracle.compound("Pos", pos, "block_pos", at, "facing", (Tag)ByteTag.valueOf((byte)(n++ % 5)), "variant", v.key().identifier().toString()));
    data.put("minecraft:painting", paintings);
    for (var e : data.entrySet()) for (var tag : e.getValue()) {
      var entity = BuiltInRegistries.ENTITY_TYPE.getValue(Identifier.parse(e.getKey())).create(level, EntitySpawnReason.LOAD);
      entity.setUUID(new UUID(3, 4)); entity.setId(300);
      load(entity, tag);
      entity.setUUID(new UUID(3, 4));
      var o = new JsonObject(); o.addProperty("type", e.getKey()); o.addProperty("data", hex(tag)); o.addProperty("save", hex(saved(entity)));
      var values = entity.getEntityData().getNonDefaultValues();
      var meta = buffer(); ClientboundSetEntityDataPacket.STREAM_CODEC.encode(meta, new ClientboundSetEntityDataPacket(300, values == null ? List.of() : values));
      o.addProperty("metadata", hex(meta));
      var spawn = buffer(); ClientboundAddEntityPacket.STREAM_CODEC.encode(spawn, (ClientboundAddEntityPacket)(Object)entity.getAddEntityPacket(null)); o.addProperty("spawn", hex(spawn));
      o.add("box", box(entity.getBoundingBox())); o.add("position", MobAiOracle.bits(entity.position())); o.add("tracked", MobAiOracle.bits(entity.trackingPosition()));
      o.addProperty("pick", hex(entity.getPickResult()));
      out.add(o);
    }
    return out;
  }

  static List<ItemStack> held() {
    var named = new ItemStack(Items.STICK, 5); named.set(DataComponents.CUSTOM_NAME, Component.literal("Rod"));
    return List.of(ItemStack.EMPTY, new ItemStack(Items.APPLE), named);
  }

  static HangingEntity subject(int kind, ItemStack item, boolean fixed, boolean invulnerable, boolean named) {
    var at = new BlockPos(5, 70, -9); HangingEntity e;
    if (kind == 2) e = new Painting(level, at, Direction.EAST, variants().get(3));
    else { var f = frame(kind == 1, at, kind == 1 ? Direction.UP : Direction.NORTH); f.setItem(item, false); f.setRotation(3); e = f; }
    var tag = saved(e); if (e instanceof ItemFrame) tag.putBoolean("Fixed", fixed); tag.putBoolean("Invulnerable", invulnerable); load(e, tag);
    if (named) e.setCustomName(Component.literal("Mine"));
    return e;
  }

  static JsonArray hits() throws Exception {
    var out = new JsonArray();
    var survivor = new BucketMobOracle.BucketPlayer(false); var creative = new BucketMobOracle.BucketPlayer(true);
    var zombie = MobAiOracle.mob("minecraft:zombie", level); var s = level.sources;
    var sources = new LinkedHashMap<String, DamageSource>();
    sources.put("survivor", s.playerAttack(survivor)); sources.put("creative", s.playerAttack(creative)); sources.put("mob", s.mobAttack(zombie));
    sources.put("explosion", s.explosion(null, null)); sources.put("player_explosion", s.explosion(null, survivor)); sources.put("fire", s.inFire());
    sources.put("thrown", s.thrown(null, survivor)); sources.put("creative_thrown", s.thrown(null, creative));
    sources.put("mob_thrown", s.thrown(null, zombie)); sources.put("void", s.fellOutOfWorld()); sources.put("kill", s.genericKill());
    for (int kind = 0; kind < 3; kind++) for (var item : held()) for (int flags = 0; flags < 8; flags++) for (var source : sources.entrySet()) for (int rules = 0; rules < 4; rules++) {
      if (kind == 2 && (!item.isEmpty() || (flags & 1) != 0)) continue;
      level.rules.set(GameRules.MOB_GRIEFING, (rules & 1) == 0, null); level.rules.set(GameRules.ENTITY_DROPS, (rules & 2) == 0, null);
      level.log = null;
      var e = subject(kind, item, (flags & 1) != 0, (flags & 2) != 0, (flags & 4) != 0);
      level.log = new JsonArray();
      var o = new JsonObject(); o.addProperty("kind", kind); o.addProperty("item", hex(item)); o.addProperty("flags", flags); o.addProperty("source", source.getKey());
      o.addProperty("rules", rules);
      o.addProperty("hurt", e.hurtServer(level, source.getValue(), 3f)); o.addProperty("removed", e.isRemoved());
      o.addProperty("left", e instanceof ItemFrame f ? hex(f.getItem()) : null); o.add("log", level.log); out.add(o);
    }
    level.rules.set(GameRules.MOB_GRIEFING, true, null); level.rules.set(GameRules.ENTITY_DROPS, true, null); level.log = null;
    return out;
  }

  static JsonArray uses() {
    var out = new JsonArray();
    for (int kind = 0; kind < 3; kind++) for (var item : held()) for (var hand : held()) for (int flags = 0; flags < 2; flags++) for (boolean creative : new boolean[]{false, true}) {
      if (kind == 2 && (!item.isEmpty() || flags != 0)) continue;
      level.log = null;
      var e = subject(kind, item, flags == 1, false, false); var player = new BucketMobOracle.BucketPlayer(creative);
      player.setItemInHand(InteractionHand.MAIN_HAND, hand.copy());
      level.log = new JsonArray();
      var result = e.interact(player, InteractionHand.MAIN_HAND, Vec3.ZERO);
      var o = new JsonObject(); o.addProperty("kind", kind); o.addProperty("item", hex(item)); o.addProperty("held", hex(hand)); o.addProperty("fixed", flags == 1);
      o.addProperty("creative", creative); o.addProperty("taken", result.consumesAction()); o.addProperty("after", hex(player.getItemInHand(InteractionHand.MAIN_HAND)));
      if (e instanceof ItemFrame f) { o.addProperty("left", hex(f.getItem())); o.addProperty("rotation", f.getRotation()); o.addProperty("output", f.getAnalogOutput()); }
      o.add("log", level.log); out.add(o);
    }
    level.log = null; return out;
  }

  @SuppressWarnings({"unchecked", "rawtypes"})
  static void boot() throws Exception {
    var lookup = AnimalOracle.boot();
    MobAiOracle.unsafe = (sun.misc.Unsafe)MobAiOracle.field(sun.misc.Unsafe.class, "theUnsafe").get(null);
    var all = new ArrayList<Registry<?>>();
    var damage = MobAiOracle.registry(Registries.DAMAGE_TYPE, lookup); var paintings = MobAiOracle.registry(Registries.PAINTING_VARIANT, lookup);
    all.add(damage); all.add(paintings); all.add(MobAiOracle.registry(Registries.ENCHANTMENT, lookup));
    BuiltInRegistries.REGISTRY.forEach(all::add);
    try (var resources = new net.minecraft.server.packs.resources.MultiPackResourceManager(net.minecraft.server.packs.PackType.SERVER_DATA,
        List.of(net.minecraft.server.packs.repository.ServerPacksSource.createVanillaPackSource().fullResources()))) {
      for (var r : List.of(BuiltInRegistries.BLOCK, BuiltInRegistries.FLUID, BuiltInRegistries.ENTITY_TYPE, BuiltInRegistries.ITEM, damage, paintings))
        MobAiOracle.bind(resources, (Registry)r);
      // `getTagOrEmpty` reads the registry's own tag sets, which binding the
      // holders alone leaves empty.
      Map tags = net.minecraft.tags.TagLoader.loadTagsForRegistry(resources, Registries.PAINTING_VARIANT, (id, required) -> (Optional)paintings.get((Identifier)id));
      paintings.prepareTagReload(new net.minecraft.tags.TagLoader.LoadResult(Registries.PAINTING_VARIANT, tags)).apply();
    }
    registries = new RegistryAccess.ImmutableRegistryAccess(all).freeze();
    level = MobAiOracle.probe(wall, lookup, registries, null);
    level.sources = new DamageSources(registries);
    BucketMobOracle.registries = registries; BucketMobOracle.level = level;
  }

  public static void main(String[] args) throws Exception {
    boot();
    var out = new JsonObject();
    if (args[0].equals("facts")) out = facts();
    else {
      out.add("boxes", boxes()); out.add("walls", walls()); out.add("saves", saves()); out.add("hits", hits()); out.add("uses", uses());
    }
    var json = new GsonBuilder().disableHtmlEscaping().serializeNulls(); if (args[0].equals("facts")) json.setPrettyPrinting();
    Files.writeString(Path.of(args[1]), json.create().toJson(out) + "\n");
    System.out.println("PASS: " + args[0]);
  }
}
