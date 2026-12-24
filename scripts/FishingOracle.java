import com.google.gson.*;
import java.lang.reflect.Field;
import java.nio.file.*;
import java.util.*;
import java.util.concurrent.atomic.AtomicLong;
import java.util.function.Consumer;
import java.util.function.Predicate;
import net.minecraft.SharedConstants;
import net.minecraft.core.*;
import net.minecraft.core.particles.ParticleOptions;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.server.Bootstrap;
import net.minecraft.server.PlayerAdvancements;
import net.minecraft.server.ReloadableServerRegistries;
import net.minecraft.server.level.*;
import net.minecraft.sounds.*;
import net.minecraft.stats.Stat;
import net.minecraft.world.damagesource.*;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.item.ItemEntity;
import net.minecraft.world.entity.projectile.*;
import net.minecraft.world.flag.FeatureFlagSet;
import net.minecraft.world.item.*;
import net.minecraft.world.level.BlockGetter;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.border.WorldBorder;
import net.minecraft.world.level.gameevent.GameEvent;
import net.minecraft.world.level.gamerules.GameRules;
import net.minecraft.world.level.levelgen.LegacyRandomSource;
import net.minecraft.world.level.material.FluidState;
import net.minecraft.world.level.storage.loot.*;
import net.minecraft.world.level.storage.loot.entries.LootItem;
import net.minecraft.world.phys.*;

/**
 * Vanilla fishing hooks (VMC-034q): `new FishingHook(player, ...)`,
 * `FishingHook.tick` and `retrieve` over a probe level holding a block scene,
 * an angler and what the hook may meet, each tick as
 * `ServerLevel.tickNonPassenger` runs it. A row holds the hook after the
 * tick with the state of its random, what its tick read (the angler, the
 * weather, the sky, what it may hit) and what it sent (sounds, particles, the
 * block it hit). A cast is reeled in at its end: the wear, the pull, the
 * catch (a loot table of one cod) and its orb.
 * Usage: FishingOracle OUT.json
 */
public class FishingOracle {
  static sun.misc.Unsafe unsafe;

  static class Server extends net.minecraft.server.dedicated.DedicatedServer {
    net.minecraft.util.debug.ServerDebugSubscribers subscribers;
    private Server() { super(null,null,null,null,Optional.empty(),null,null,null,null,null); }
    public net.minecraft.util.debug.ServerDebugSubscribers debugSubscribers() { return subscribers; }
    public ReloadableServerRegistries.Holder reloadableRegistries() {
      return new ReloadableServerRegistries.Holder(RegistryAccess.EMPTY) {
        public LootTable getLootTable(net.minecraft.resources.ResourceKey<LootTable> key) {
          return LootTable.lootTable().withPool(LootPool.lootPool().add(LootItem.lootTableItem(Items.COD))).build();
        }
      };
    }
  }

  static class Probe extends ProjectileOracle.Probe {
    Server host;
    public net.minecraft.server.MinecraftServer getServer() { return host; }
    boolean rain, sky; long time; JsonArray cues; List<Entity> spawned; int event;
    public boolean isRainingAt(BlockPos p) { return rain; }
    public boolean canSeeSky(BlockPos p) { return sky; }
    public long getGameTime() { return time; }
    public FeatureFlagSet enabledFeatures() { return net.minecraft.world.flag.FeatureFlags.DEFAULT_FLAGS; }
    public Entity getEntity(int id) { for (var e : entities) if (e.getId() == id) return e; return null; }
    public void broadcastEntityEvent(Entity e, byte b) { event = b; }
    public boolean addFreshEntity(Entity e) { spawned.add(e); return true; }
    public net.minecraft.util.RandomSource getRandom() { return net.minecraft.util.RandomSource.create(3L); }
    public void playSound(Entity except, double x, double y, double z, SoundEvent s, SoundSource c, float v, float p) {
      var a = new JsonArray(); a.add("sound"); a.add(s.location().toString()); a.add(c.getName());
      a.add(Float.floatToRawIntBits(v)); a.add(Float.floatToRawIntBits(p)); cues.add(a);
    }
    public <T extends ParticleOptions> int sendParticles(T o, double x, double y, double z, int n, double a, double b, double c, double s) {
      var r = new JsonArray(); r.add("particles"); r.add(BuiltInRegistries.PARTICLE_TYPE.getKey(o.getType()).toString());
      r.add(bits(new Vec3(x, y, z))); r.add(n); r.add(bits(new Vec3(a, b, c))); r.add(bits(s)); cues.add(r); return 0;
    }
  }

  static class None extends PlayerAdvancements {
    None() { super(null, null, null, null, null); }
    public <T extends net.minecraft.advancements.CriterionTriggerInstance> Map<TriggerInstanceKey, T> getTriggerMapForType(net.minecraft.advancements.triggers.CriterionTrigger<T> t) { return null; }
  }
  static None none;

  static class Angler extends ServerPlayer {
    Probe world; ItemStack held; boolean alive; int fish;
    private Angler() { super(null, null, null, null); }
    public ServerLevel level() { return world; }
    public ItemStack getMainHandItem() { return held; }
    public ItemStack getOffhandItem() { return ItemStack.EMPTY; }
    public boolean canInteractWithLevel() { return alive; }
    public boolean isSpectator() { return false; }
    public boolean isAlive() { return true; }
    public boolean canBeHitByProjectile() { return true; }
    public boolean isPickable() { return true; }
    public float getLuck() { return 0; }
    public PlayerAdvancements getAdvancements() { return none; }
    public void awardStat(Stat<?> stat, int n) { fish += n; }
    public void awardStat(net.minecraft.resources.Identifier stat, int n) { fish += n; }
  }

  /** A body that turns projectiles back as a breeze does. */
  static class Mirror extends ProjectileOracle.Target {
    Mirror(Probe level) { super(level); }
    public ProjectileDeflection deflection(Projectile p) { return ProjectileDeflection.REVERSE; }
  }

  static class Hook extends FishingHook {
    JsonObject met;
    Hook(Angler a, Probe l, int luck, int lure) { super(a, l, luck, lure); }
    public boolean hurtServer(ServerLevel l, DamageSource s, float f) { return false; }
    protected void onHitBlock(BlockHitResult r) { met = ProjectileOracle.block(r); super.onHitBlock(r); }
    protected void onHitEntity(EntityHitResult r) { met = ProjectileOracle.entity(r); super.onHitEntity(r); }
    public boolean deflect(ProjectileDeflection d, Entity e, EntityReference<Entity> o, boolean a, Vec3 p) {
      met = new JsonObject(); met.addProperty("kind", e == null ? "border" : "deflected"); return super.deflect(d, e, o, a, p);
    }
  }

  static String bits(double d) { return HexFormat.of().toHexDigits(Double.doubleToRawLongBits(d)); }
  static JsonArray bits(Vec3 v) { var a = new JsonArray(); a.add(bits(v.x)); a.add(bits(v.y)); a.add(bits(v.z)); return a; }

  static AtomicLong seed(Entity e) throws Exception {
    var random = MobTravelOracle.field(Entity.class, "random").get(e);
    return (AtomicLong)MobTravelOracle.field(LegacyRandomSource.class, "seed").get(random);
  }

  static Object of(Hook h, String name) throws Exception { return MobTravelOracle.field(FishingHook.class, name).get(h); }

  static JsonObject state(Hook h) throws Exception {
    var o = new JsonObject();
    o.add("position", bits(h.position())); o.add("velocity", bits(h.getDeltaMovement()));
    o.addProperty("yaw", Float.floatToRawIntBits(h.getYRot())); o.addProperty("pitch", Float.floatToRawIntBits(h.getXRot()));
    o.addProperty("in_water", h.isInWater()); o.addProperty("on_ground", h.onGround());
    o.addProperty("left_owner", ProjectileOracle.leftOwner.getBoolean(h));
    o.add("stuck", bits((Vec3)MobTravelOracle.field(Entity.class, "stuckSpeedMultiplier").get(h)));
    o.addProperty("fall", bits(h.fallDistance));
    o.addProperty("state", of(h, "currentState").toString());
    for (var name : List.of("life", "nibble", "timeUntilLured", "timeUntilHooked", "outOfWaterTime")) o.addProperty(name, (int)of(h, name));
    o.addProperty("fishAngle", Float.floatToRawIntBits((float)of(h, "fishAngle")));
    o.addProperty("openWater", h.isOpenWaterFishing()); o.addProperty("biting", (boolean)of(h, "biting"));
    o.addProperty("hooked", h.getHookedIn() == null ? null : h.getHookedIn().getId());
    o.addProperty("random", seed(h).get());
    return o;
  }

  static JsonArray targets(Probe level) {
    var out = new JsonArray();
    for (var e : level.entities) {
      if (e.isRemoved()) continue;
      var o = new JsonObject(); o.addProperty("id", e.getId()); o.add("position", bits(e.position()));
      o.addProperty("height", Float.floatToRawIntBits(e.getBbHeight())); o.addProperty("deflects", e instanceof Mirror);
      var b = e.getBoundingBox(); var a = new JsonArray();
      for (double v : new double[]{b.minX, b.minY, b.minZ, b.maxX, b.maxY, b.maxZ}) a.add(bits(v));
      o.add("box", a); out.add(o);
    }
    return out;
  }

  record Scene(String name, List<ProjectileOracle.Block> blocks, double border, List<Object> near) {}

  /** What happens to a cast before tick `t`. */
  interface Script { void before(int t, Probe level, Angler angler, Hook hook) throws Exception; }

  static final Script NOTHING = (t, l, a, h) -> {};

  static Angler angler(Probe level, Vec3 at, float yaw, float pitch) throws Exception {
    var a = (Angler)unsafe.allocateInstance(Angler.class);
    a.world = level; a.held = new ItemStack(Items.FISHING_ROD); a.alive = true;
    MobTravelOracle.setFinal(Entity.class, "type", a, EntityTypes.PLAYER);
    MobTravelOracle.setFinal(Entity.class, "level", a, level);
    MobTravelOracle.setFinal(Entity.class, "position", a, at);
    MobTravelOracle.setFinal(Entity.class, "blockPosition", a, BlockPos.containing(at));
    MobTravelOracle.setFinal(Entity.class, "passengers", a, com.google.common.collect.ImmutableList.of());
    MobTravelOracle.setFinal(Entity.class, "dimensions", a, EntityTypes.PLAYER.getDimensions());
    MobTravelOracle.setFinal(Entity.class, "uuid", a, new UUID(5, 6));
    MobTravelOracle.field(Entity.class, "eyeHeight").setFloat(a, EntityTypes.PLAYER.getDimensions().eyeHeight());
    a.setId(level.getNextEntityId());
    a.setYRot(yaw); a.setXRot(pitch);
    a.setBoundingBox(EntityTypes.PLAYER.getDimensions().makeBoundingBox(at));
    return a;
  }

  static void walk(Angler a, Vec3 to) throws Exception {
    MobTravelOracle.setFinal(Entity.class, "position", a, to);
    a.setBoundingBox(EntityTypes.PLAYER.getDimensions().makeBoundingBox(to));
  }

  /** One cast from `at`: until it ends, for `ticks` ticks, or (`bite`) a few ticks into its first bite. */
  static JsonObject run(Scene scene, Vec3 at, float yaw, float pitch, int lure, long uuid, int ticks, boolean bite, int weather, Script script) throws Exception {
    var level = (Probe)unsafe.allocateInstance(Probe.class);
    level.blocks = new HashMap<>(); level.entities = new ArrayList<>(); level.spawned = new ArrayList<>(); level.cues = new JsonArray();
    level.rules = new GameRules(FeatureFlagSet.of());
    level.sources = (DamageSources)unsafe.allocateInstance(ProjectileOracle.Sources.class);
    level.border = new WorldBorder();
    if (scene.border > 0) level.border.setSize(scene.border);
    level.env = net.minecraft.world.attribute.EnvironmentAttributeSystem.builder().build();
    var server = (Server)unsafe.allocateInstance(Server.class);
    server.subscribers = new net.minecraft.util.debug.ServerDebugSubscribers(server);
    level.host = server;
    for (var b : scene.blocks) level.blocks.put(new BlockPos(b.x(), b.y(), b.z()), b.state());
    MobTravelOracle.setFinal(ServerLevel.class, "players", level, new ArrayList<ServerPlayer>());
    level.time = 1000 + uuid * 977;
    var angler = angler(level, at, yaw, pitch);
    level.entities.add(angler);
    for (var n : scene.near) {
      Entity e;
      if (n instanceof ItemStack s) { e = new ItemEntity(level, 3.5, 64, .5, s); e.setPos(new Vec3(3.5, 64, .5)); }
      else if (n.equals("breeze")) { e = new Mirror(level); e.setSilent(true); e.snapTo(4.5, 64, .5, 0, 0);
      } else { var v = (Vec3)n; e = new ProjectileOracle.Target(level); e.setSilent(true); e.snapTo(v.x, v.y, v.z, 0, 0); }
      level.entities.add(e);
    }
    var hook = new Hook(angler, level, 0, lure);
    hook.setUUID(new UUID(17, uuid * 0x9E3779B97F4A7C15L));
    hook.setId(level.getNextEntityId());
    var out = new JsonObject();
    out.addProperty("name", scene.name); out.addProperty("angler", angler.getId()); out.addProperty("lure", lure);
    out.addProperty("uuid", hook.getUUID().getLeastSignificantBits());
    var cast = new JsonObject();
    cast.add("feet", bits(at)); cast.addProperty("eye", bits(angler.getEyeY()));
    cast.addProperty("yaw", Float.floatToRawIntBits(yaw)); cast.addProperty("pitch", Float.floatToRawIntBits(pitch));
    // The random's state before the cast's six doubles (its generator run backwards).
    long before = seed(hook).get();
    for (int i = 0; i < 12; i++) before = (before - 0xBL) * 0xDFE05BCB1365L & (1L << 48) - 1;
    cast.addProperty("random", before);
    out.add("cast", cast);
    var bs = new JsonArray();
    for (var b : scene.blocks) { var a = new JsonArray(); a.add(b.x()); a.add(b.y()); a.add(b.z()); a.add(Block.getId(b.state())); bs.add(a); }
    out.add("blocks", bs);
    if (scene.border > 0) {
      var a = new JsonArray();
      for (double v : new double[]{level.border.getMinX(), level.border.getMinZ(), level.border.getMaxX(), level.border.getMaxZ()}) a.add(bits(v));
      out.add("border", a);
    }
    out.add("start", state(hook));
    var trace = new JsonArray(); int left = -1; JsonArray seen = null;
    for (int t = 0; t < ticks && !hook.isRemoved() && left != 0; t++) {
      level.time++; level.cues = new JsonArray(); hook.met = null;
      level.rain = weather == 1 || weather == 2 && t / 40 % 2 == 0; level.sky = weather != 3;
      script.before(t, level, angler, hook);
      var row = new JsonObject();
      row.addProperty("time", level.time); row.addProperty("rains", level.rain); row.addProperty("sky", level.sky);
      row.add("owner", bits(angler.position()));
      row.addProperty("fishes", angler.alive && angler.held.is(Items.FISHING_ROD));
      // Only when they changed.
      var near = targets(level);
      if (!near.equals(seen)) row.add("targets", near);
      seen = near;
      hook.setOldPosAndRot(); hook.tickCount++; hook.tick();
      row.add("after", state(hook)); row.add("met", hook.met); row.add("cues", level.cues);
      row.addProperty("gone", hook.isRemoved());
      trace.add(row);
      if (bite && (int)of(hook, "nibble") > 0 && left < 0) left = 4;
      if (left > 0) left--;
    }
    out.add("ticks", trace);
    if (!hook.isRemoved()) {
      var held = hook.getHookedIn();
      if (held != null) held.setDeltaMovement(new Vec3(.125, .25, -.5));
      hook.getRandom(); level.event = 0;
      var reel = new JsonObject(); reel.addProperty("self", held == angler);
      reel.addProperty("random", seed(hook).get());
      reel.add("owner", bits(angler.position()));
      reel.addProperty("item", held instanceof ItemEntity);
      reel.addProperty("wear", hook.retrieve(angler.held));
      reel.addProperty("event", level.event); reel.addProperty("fish", angler.fish);
      if (held != null) reel.add("pulled", bits(held.getDeltaMovement()));
      for (var e : level.spawned)
        if (e instanceof ItemEntity i) { reel.add("item_at", bits(i.position())); reel.add("item_velocity", bits(i.getDeltaMovement())); }
        else if (e instanceof ExperienceOrb o) { reel.add("orb_at", bits(o.position())); reel.addProperty("orb", o.getValue()); }
      out.add("reel", reel);
    }
    return out;
  }

  public static void main(String[] args) throws Exception {
    SharedConstants.tryDetectVersion(); Bootstrap.bootStrap();
    BuiltInRegistries.DATA_COMPONENT_INITIALIZERS.build(net.minecraft.data.registries.VanillaRegistries.createWorldLookup()).forEach(c -> c.apply());
    try (var resources = new net.minecraft.server.packs.resources.MultiPackResourceManager(net.minecraft.server.packs.PackType.SERVER_DATA,
        List.of(net.minecraft.server.packs.repository.ServerPacksSource.createVanillaPackSource().fullResources()))) {
      for (var r : List.of(BuiltInRegistries.BLOCK, BuiltInRegistries.FLUID, BuiltInRegistries.ENTITY_TYPE, BuiltInRegistries.ITEM)) MobTravelOracle.bind(resources, r);
    }
    unsafe = (sun.misc.Unsafe)MobTravelOracle.field(sun.misc.Unsafe.class, "theUnsafe").get(null);
    MobTravelOracle.unsafe = unsafe; ProjectileOracle.unsafe = unsafe;
    none = (None)unsafe.allocateInstance(None.class);
    ProjectileOracle.leftOwner = MobTravelOracle.field(Projectile.class, "leftOwner");
    var cases = new JsonArray(); long id = 0;
    var bank = new Vec3(.5, 64, .5);
    // Casts over land and into what stands there, to the end of their flight.
    for (var name : List.of("floor", "wall", "slab", "pool", "current", "bell_east", "slime", "honey", "soul_sand", "web", "snow", "columns", "berries"))
      for (float yaw : new float[]{-90, -75.3f, -110}) for (float pitch : new float[]{-35, 4, 60})
        cases.add(run(new Scene(name, scene(name), 0, List.of()), bank, yaw, pitch, 0, ++id, 60, false, 0, NOTHING));
    cases.add(run(new Scene("border", scene("floor"), 9, List.of()), bank, -88, -4, 0, ++id, 60, false, 0, NOTHING));
    cases.add(run(new Scene("lies", scene("floor"), 0, List.of()), bank, -90, 20, 0, ++id, 1300, false, 0, NOTHING));
    // What a hook sticks to: a body, an item, one that turns it back; it is
    // led about, dies or goes, and the hook flies on.
    for (var near : List.<List<Object>>of(List.of(new Vec3(4.5, 64, .5)), List.of(new ItemStack(Items.DIAMOND, 3)), List.of("breeze"), List.of(new Vec3(3.5, 64, 0), new Vec3(4.5, 64, 1.2))))
      for (float pitch : new float[]{8, 20, 28})
        for (int end : new int[]{0, 1})
          cases.add(run(new Scene("held", scene("floor"), 0, near), bank, -90, pitch, 0, ++id, 50, false, 0, (t, l, a, h) -> {
            var held = h.getHookedIn();
            if (held != null && held != a && t < 35) held.setPos(held.getX() + .1, held.getY() + .02, held.getZ() - .05);
            if (held != null && held != a && t == 35 && end == 1) { l.entities.remove(held); MobTravelOracle.field(Entity.class, "removalReason").set(held, Entity.RemovalReason.DISCARDED); }
          }));
    // What ends a hook: no rod, an angler dead or out of reach.
    for (int end = 0; end < 3; end++) {
      int e = end;
      cases.add(run(new Scene("ends", scene("sea"), 0, List.of()), bank, -90, 10, 0, ++id, 60, false, 0, (t, l, a, h) -> {
        if (t < 30) return;
        if (e == 0) a.held = new ItemStack(Items.STICK);
        if (e == 1) a.alive = false;
        if (e == 2) walk(a, a.position().add(-1.7, 0, 0));
      }));
    }
    // Long waits in still and shallow water, with rain, a roof and lure: one
    // or more fish come and go. Then casts reeled in at a bite.
    for (var name : List.of("sea", "pool", "lilies", "grown", "columns"))
      for (int weather = 0; weather < 4; weather++)
        cases.add(run(new Scene("wait_" + name, scene(name), 0, List.of()), bank, -90, 5, weather % 2 * 200, ++id, 900, false, weather, NOTHING));
    for (var name : List.of("sea", "current"))
      for (int i = 0; i < 6; i++)
        cases.add(run(new Scene("bite_" + name, scene(name), 0, List.of()), bank, -95 + i * 2, 5 + i, 300, ++id, 900, true, 1, NOTHING));
    // Casts at random through random blocks.
    var random = new Random(26); var palette = palette();
    for (int i = 0; i < 80; i++) {
      var blocks = new ArrayList<>(scene(i % 2 == 0 ? "floor" : "sea"));
      for (int n = 0; n < 160; n++)
        blocks.add(new ProjectileOracle.Block(random.nextInt(13) - 2, 62 + random.nextInt(7), random.nextInt(11) - 5, palette.get(random.nextInt(palette.size()))));
      cases.add(run(new Scene("random", blocks, 0, List.of()), bank, random.nextFloat() * 360 - 180, random.nextFloat() * 150 - 75, random.nextInt(4) * 100, ++id, 120, false, random.nextInt(4), NOTHING));
    }
    var out = new JsonObject(); out.addProperty("version", "26.3");
    out.addProperty("server_sha1", "33680f5f2ac32864d6d7cf5e56a705fdb3e05f4c"); out.add("cases", cases);
    Files.writeString(Path.of(args[0]), new Gson().toJson(out));
    int ticks = 0; for (var c : cases) ticks += c.getAsJsonObject().getAsJsonArray("ticks").size();
    System.out.println("PASS: " + cases.size() + " vanilla casts, " + ticks + " ticks.");
  }

  static List<BlockState> palette() { return List.of(
      Blocks.WATER.defaultBlockState(), Blocks.WATER.defaultBlockState(), Blocks.WATER.defaultBlockState().setValue(LiquidBlock.LEVEL, 3),
      Blocks.WATER.defaultBlockState().setValue(LiquidBlock.LEVEL, 8), Blocks.LAVA.defaultBlockState(), Blocks.STONE.defaultBlockState(),
      Blocks.OAK_FENCE.defaultBlockState(), Blocks.STONE_SLAB.defaultBlockState(), Blocks.OAK_STAIRS.defaultBlockState(), Blocks.COBWEB.defaultBlockState(),
      Blocks.SLIME_BLOCK.defaultBlockState(), Blocks.HONEY_BLOCK.defaultBlockState(), Blocks.LILY_PAD.defaultBlockState(), Blocks.SEAGRASS.defaultBlockState(),
      Blocks.POWDER_SNOW.defaultBlockState(), Blocks.SOUL_SAND.defaultBlockState(), Blocks.CACTUS.defaultBlockState(), Blocks.GLASS_PANE.defaultBlockState(),
      Blocks.BUBBLE_COLUMN.defaultBlockState().setValue(BubbleColumnBlock.DRAG_DOWN, false), Blocks.BUBBLE_COLUMN.defaultBlockState(), Blocks.SHORT_GRASS.defaultBlockState()); }

  static List<ProjectileOracle.Block> scene(String name) {
    var out = new ArrayList<>(ProjectileOracle.scene(name));
    var water = Blocks.WATER.defaultBlockState();
    var floor = switch (name) {
      case "slime" -> Blocks.SLIME_BLOCK; case "honey" -> Blocks.HONEY_BLOCK; case "soul_sand" -> Blocks.SOUL_SAND;
      case "snow" -> Blocks.POWDER_SNOW; case "web" -> Blocks.COBWEB; case "berries" -> Blocks.SWEET_BERRY_BUSH; default -> null;
    };
    if (floor != null) for (int x = 2; x <= 12; x++) for (int z = -8; z <= 8; z++) for (int y = 63; y < 66; y++)
      if (y == 63 || x > 7) out.add(new ProjectileOracle.Block(x, y, z, floor.defaultBlockState()));
    if (List.of("sea", "lilies", "grown", "columns").contains(name))
      for (int x = 1; x <= 12; x++) for (int z = -12; z <= 12; z++) for (int y = 59; y < 64; y++) {
        var state = water;
        if (name.equals("grown") && y < 63) state = Blocks.SEAGRASS.defaultBlockState();
        if (name.equals("columns") && x % 3 != 0) state = Blocks.BUBBLE_COLUMN.defaultBlockState().setValue(BubbleColumnBlock.DRAG_DOWN, x % 3 == 1);
        out.add(new ProjectileOracle.Block(x, y, z, state));
        if (y == 63 && name.equals("lilies") && (x + z) % 3 == 0) out.add(new ProjectileOracle.Block(x, 64, z, Blocks.LILY_PAD.defaultBlockState()));
      }
    return out;
  }
}
