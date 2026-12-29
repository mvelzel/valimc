import com.google.gson.*;
import java.lang.reflect.*;
import java.nio.file.*;
import java.util.*;
import java.util.function.Predicate;
import net.minecraft.SharedConstants;
import net.minecraft.core.*;
import net.minecraft.core.particles.ParticleOptions;
import net.minecraft.server.Bootstrap;
import net.minecraft.server.level.ServerLevel;
import net.minecraft.sounds.SoundEvent;
import net.minecraft.sounds.SoundSource;
import net.minecraft.util.RandomSource;
import net.minecraft.world.damagesource.DamageSource;
import net.minecraft.world.damagesource.DamageSources;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.monster.zombie.Zombie;
import net.minecraft.world.entity.projectile.*;
import net.minecraft.world.entity.projectile.arrow.Arrow;
import net.minecraft.world.entity.projectile.hurtingprojectile.*;
import net.minecraft.world.entity.projectile.throwableitemprojectile.*;
import net.minecraft.world.flag.FeatureFlagSet;
import net.minecraft.world.item.ItemStack;
import net.minecraft.world.item.Items;
import net.minecraft.world.level.BlockGetter;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.block.LiquidBlock;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.border.WorldBorder;
import net.minecraft.world.level.gameevent.GameEvent;
import net.minecraft.world.level.gamerules.GameRules;
import net.minecraft.world.level.material.FluidState;
import net.minecraft.world.phys.*;

/**
 * Real vanilla projectile ticks (VMC-037o): `AbstractArrow.tick`,
 * `ThrowableProjectile.tick` (a snowball, a splash potion),
 * `AbstractHurtingProjectile.tick` (small, large and dragon fireballs) and
 * `EyeOfEnder.tick` and `FireworkRocketEntity.tick` (VMC-044e6: a
 * villager's rockets flying up, rockets under a ceiling and one shot at a
 * zombie, with the zombies the explosion hurts and by how much) over a probe
 * level holding a block scene and standing
 * zombies to hit, each tick as `ServerLevel.tickNonPassenger` runs it. Hits
 * are recorded where `onHit` (an arrow's `onHitEntity`, `onHitBlock` and
 * border deflection) receives them; an arrow's block hit then runs as
 * vanilla's, every other hit ends the flight. Sounds, particles and game
 * events are left out.
 * Usage: ProjectileOracle OUT.json
 */
public class ProjectileOracle {
  static sun.misc.Unsafe unsafe;

  static class Server extends net.minecraft.server.dedicated.DedicatedServer {
    net.minecraft.util.debug.ServerDebugSubscribers subscribers;
    private Server() { super(null,null,null,null,Optional.empty(),null,null,null,null,null); }
    public net.minecraft.util.debug.ServerDebugSubscribers debugSubscribers() { return subscribers; }
  }

  static class Probe extends ServerLevel {
    net.minecraft.world.attribute.EnvironmentAttributeSystem env;
    public net.minecraft.world.attribute.EnvironmentAttributeSystem environmentAttributes() { return env; }
    Server server;
    public net.minecraft.server.MinecraftServer getServer() { return server; }
    Map<BlockPos, BlockState> blocks; List<Entity> entities; GameRules rules; DamageSources sources; WorldBorder border;
    Probe() { super(null,null,null,null,null,null, List.of(),false); }
    public BlockState getBlockState(BlockPos p) { return blocks.getOrDefault(p, Blocks.AIR.defaultBlockState()); }
    public FluidState getFluidState(BlockPos p) { return getBlockState(p).getFluidState(); }
    public net.minecraft.world.level.blockscan.BlockMatcher findBlocksIn(BlockPos from, BlockPos to) { return new WildOracle.Box(this, from, to); }
    public BlockGetter getChunkForCollisions(int x, int z) { return this; }
    int ids; net.minecraft.world.level.chunk.ChunkAccess chunk;
    public net.minecraft.world.level.chunk.ChunkAccess getChunk(int x, int z, net.minecraft.world.level.chunk.status.ChunkStatus s, boolean load) {
      if (chunk == null) {
        try {
          chunk = (net.minecraft.world.level.chunk.ChunkAccess)unsafe.allocateInstance(net.minecraft.world.level.chunk.ProtoChunk.class);
          var sections = new net.minecraft.world.level.chunk.LevelChunkSection[24];
          for (int i = 0; i < 24; i++) {
            sections[i] = (net.minecraft.world.level.chunk.LevelChunkSection)unsafe.allocateInstance(net.minecraft.world.level.chunk.LevelChunkSection.class);
            MobTravelOracle.field(net.minecraft.world.level.chunk.LevelChunkSection.class, "fluidCount").setShort(sections[i], (short)1);
            MobTravelOracle.field(net.minecraft.world.level.chunk.LevelChunkSection.class, "tickingFluidCount").setShort(sections[i], (short)1);
          }
          MobTravelOracle.setFinal(net.minecraft.world.level.chunk.ChunkAccess.class, "sections", chunk, sections);
          MobTravelOracle.setFinal(net.minecraft.world.level.chunk.ChunkAccess.class, "levelHeightAccessor", chunk, this);
        } catch (Exception e) { throw new RuntimeException(e); }
      }
      return chunk;
    }
    // What a burning one that went out in a cauldron or powder snow did to it (VMC-097h).
    public boolean setBlock(BlockPos p, BlockState s, int flags, int limit) { blocks.put(p.immutable(), s); return true; }
    public boolean destroyBlock(BlockPos p, boolean drops, Entity by, int limit) { blocks.remove(p); return true; }
    int splashes;
    static final RandomSource RANDOM = RandomSource.create(1L);
    public RandomSource getRandom() { return RANDOM; }
    public int getNextEntityId() { return ++ids; }
    public boolean isLoaded(BlockPos p) { return true; }
    public boolean hasChunk(int x, int z) { return true; }
    public boolean isRainingAt(BlockPos p) { return false; }
    public boolean isPositionEntityTicking(BlockPos p) { return true; }
    public WorldBorder getWorldBorder() { return border; }
    static RegistryAccess registries;
    public RegistryAccess registryAccess() {
      try { return registries == null ? registries = StructureOracle.serverRegistries() : registries; } catch (Exception e) { throw new RuntimeException(e); }
    }
    public int getMinY() { return -64; }
    public int getHeight() { return 384; }
    public long getGameTime() { return 0; }
    public GameRules getGameRules() { return rules; }
    public DamageSources damageSources() { return sources; }
    public void gameEvent(Holder<GameEvent> e, Vec3 p, GameEvent.Context c) {}
    public void gameEvent(Entity e, Holder<GameEvent> g, Vec3 p) {}
    public void broadcastEntityEvent(Entity e, byte b) {}
    public void broadcastDamageEvent(Entity e, DamageSource s) {}
    public <T extends ParticleOptions> int sendParticles(T o, double x, double y, double z, int n, double a, double b, double c, double s) {
      if (o == net.minecraft.core.particles.ParticleTypes.SPLASH) splashes++;
      return 0;
    }
    public void playSeededSound(Entity e, double x, double y, double z, Holder<SoundEvent> s, SoundSource c, float v, float p, long seed) {}
    public void playSeededSound(Entity e, Entity t, Holder<SoundEvent> s, SoundSource c, float v, float p, long seed) {}
    public List<Entity> getEntities(Entity except, AABB box, Predicate<? super Entity> test) {
      var out = new ArrayList<Entity>();
      for (var e : entities) if (e != except && e.getBoundingBox().intersects(box) && test.test(e)) out.add(e);
      return out;
    }
    // An entity gone from the scene is found nowhere (a shulker bullet's lost target).
    public Entity getEntityInAnyDimension(UUID uuid) {
      for (var e : entities) if (!e.isRemoved() && e.getUUID().equals(uuid)) return e;
      return null;
    }
    // A bell (VMC-044e5): its block entity, and whether a hit rang it (its block event).
    boolean rang;
    public net.minecraft.world.level.block.entity.BlockEntity getBlockEntity(BlockPos p) {
      var s = getBlockState(p);
      if (!s.is(Blocks.BELL)) return null;
      var bell = new net.minecraft.world.level.block.entity.BellBlockEntity(p, s);
      bell.setLevel(this);
      return bell;
    }
    public void blockEvent(BlockPos p, net.minecraft.world.level.block.Block b, int b0, int b1) { rang |= b.equals(Blocks.BELL) && b0 == 1; }
    public void playSound(Entity except, BlockPos p, SoundEvent s, SoundSource c, float v, float pitch) {}
    // A rocket's explosion looks for the living near it (VMC-044e6).
    public <T extends Entity> List<T> getEntities(net.minecraft.world.level.entity.EntityTypeTest<Entity, T> test, AABB box, Predicate<? super T> pred) {
      var out = new ArrayList<T>();
      for (var e : entities) { var t = test.tryCast(e); if (t != null && e.getBoundingBox().intersects(box) && pred.test(t)) out.add(t); }
      return out;
    }
  }

  /** Damage sources the probe needs: a rocket's (VMC-044e6), whose hurt the target records. */
  static class Sources extends DamageSources {
    private Sources() { super(null); }
    public DamageSource fireworks(FireworkRocketEntity f, Entity owner) { return null; }
    static final DamageSource ANY = new DamageSource(Holder.direct(new net.minecraft.world.damagesource.DamageType("any", 0)));
    public DamageSource inFire() { return ANY; }
    public DamageSource onFire() { return ANY; }
    public DamageSource lava() { return ANY; }
  }

  // What a rocket's explosion hurt this tick: `[id, damage bits]`.
  static List<JsonArray> hurts = new ArrayList<>();

  // A zombie standing still to be hit.
  static class Target extends Zombie {
    Target(Probe level) { super(EntityTypes.ZOMBIE, level); }
    // A rocket's explosion (VMC-044e6): its damage, recorded.
    public boolean hurtServer(ServerLevel level, DamageSource source, float damage) {
      var a = new JsonArray(); a.add(getId()); a.add(Float.floatToRawIntBits(damage)); hurts.add(a); return true;
    }
    protected net.minecraft.world.entity.ai.navigation.PathNavigation createNavigation(net.minecraft.world.level.Level level) {
      try { return (net.minecraft.world.entity.ai.navigation.PathNavigation)unsafe.allocateInstance(MobTravelOracle.Nav.class); }
      catch (Exception e) { throw new RuntimeException(e); }
    }
    public net.minecraft.world.scores.PlayerTeam getTeam() { return null; }
  }

  // Where each kind's hit arrives.
  static List<JsonObject> hits = new ArrayList<>();

  static JsonObject block(BlockHitResult r) {
    var o = new JsonObject(); o.addProperty("kind", "block"); o.add("location", bits(r.getLocation()));
    o.addProperty("face", r.getDirection().get3DDataValue());
    var c = new JsonArray(); c.add(r.getBlockPos().getX()); c.add(r.getBlockPos().getY()); c.add(r.getBlockPos().getZ()); o.add("cell", c);
    o.addProperty("inside", r.isInside()); o.addProperty("border", r.isWorldBorderHit()); return o;
  }

  static JsonObject entity(EntityHitResult r) {
    var o = new JsonObject(); o.addProperty("kind", "entity"); o.add("location", bits(r.getLocation()));
    o.addProperty("id", r.getEntity().getId()); return o;
  }

  static JsonObject recorded(HitResult r) {
    return r instanceof EntityHitResult e ? entity(e) : block((BlockHitResult)r);
  }

  static class TArrow extends Arrow {
    TArrow(Probe l, Vec3 p) { super(l, p.x, p.y, p.z, new ItemStack(Items.ARROW), null); setSilent(true); }
    // The arrow as it stops at the entity, before the tick's drag and gravity.
    protected void onHitEntity(EntityHitResult r) {
      var h = entity(r);
      try { h.add("at", state(this)); } catch (Exception e) { throw new RuntimeException(e); }
      hits.add(h); discard();
    }
    // Whether the block's own reaction rang a bell (VMC-044e5).
    protected void onHitBlock(BlockHitResult r) {
      var h = block(r); hits.add(h);
      var probe = (Probe)level(); probe.rang = false;
      super.onHitBlock(r);
      if (level().getBlockState(r.getBlockPos()).is(Blocks.BELL)) h.addProperty("rang", probe.rang);
    }
    public boolean deflect(ProjectileDeflection d, Entity e, EntityReference<Entity> o, boolean a, Vec3 p) {
      var h = new JsonObject(); h.addProperty("kind", "border"); hits.add(h); return super.deflect(d, e, o, a, p);
    }
  }

  static class TSnowball extends Snowball {
    TSnowball(Probe l, Vec3 p) { super(l, p.x, p.y, p.z, new ItemStack(Items.SNOWBALL)); }
    protected void onHit(HitResult r) { hits.add(recorded(r)); discard(); }
  }

  static class TIceBall extends IceBall {
    TIceBall(Probe l, Vec3 p) { super(l, p.x, p.y, p.z, new ItemStack(Items.ICE_BALL)); }
    protected void onHit(HitResult r) { hits.add(recorded(r)); discard(); }
    int damage(Entity target) { return getDamage(new EntityHitResult(target)); }
  }

  static class TPearl extends ThrownEnderpearl {
    TPearl(Probe l, Vec3 p) { super(EntityTypes.ENDER_PEARL, l); setPos(p); }
    protected void onHit(HitResult r) { hits.add(recorded(r)); discard(); }
  }

  static class TPotion extends ThrownSplashPotion {
    TPotion(Probe l, Vec3 p) { super(l, p.x, p.y, p.z, new ItemStack(Items.SPLASH_POTION)); }
    protected void onHit(HitResult r) { hits.add(recorded(r)); discard(); }
  }

  /** A llama's spit (VMC-046c1): it flies on through an entity, a block ends it. */
  static class TSpit extends LlamaSpit {
    TSpit(Probe l) { super(EntityTypes.LLAMA_SPIT, l); }
    protected void onHit(HitResult r) { if (r.getType() == HitResult.Type.MISS) return; hits.add(recorded(r)); if (r instanceof BlockHitResult) discard(); }
  }

  static class TSmall extends SmallFireball {
    TSmall(Probe l, Vec3 p, Vec3 d) { super(l, p.x, p.y, p.z, d); }
    protected void onHit(HitResult r) { hits.add(recorded(r)); discard(); }
  }

  static class TLarge extends LargeFireball {
    TLarge(Probe l) { super(EntityTypes.FIREBALL, l); }
    protected void onHit(HitResult r) { hits.add(recorded(r)); discard(); }
  }

  static class TDragon extends DragonFireball {
    TDragon(Probe l) { super(EntityTypes.DRAGON_FIREBALL, l); }
    protected void onHit(HitResult r) { hits.add(recorded(r)); discard(); }
  }

  /** Wind charges (VMC-043m5). */
  static class TWind extends net.minecraft.world.entity.projectile.hurtingprojectile.windcharge.WindCharge {
    TWind(Probe l) { super(EntityTypes.WIND_CHARGE, l); }
    protected void onHit(HitResult r) { hits.add(recorded(r)); discard(); }
  }

  static class TBreezeWind extends net.minecraft.world.entity.projectile.hurtingprojectile.windcharge.BreezeWindCharge {
    TBreezeWind(Probe l) { super(EntityTypes.BREEZE_WIND_CHARGE, l); }
    protected void onHit(HitResult r) { hits.add(recorded(r)); discard(); }
  }

  static class TSkull extends WitherSkull {
    TSkull(Probe l, boolean blue) { super(EntityTypes.WITHER_SKULL, l); setDangerous(blue); }
    protected void onHit(HitResult r) { hits.add(recorded(r)); discard(); }
  }

  /** A firework rocket of `flight` with `bursts` explosions (VMC-044e6), recording its hits. */
  static class TRocket extends FireworkRocketEntity {
    TRocket(Probe l, Entity owner, Vec3 p, int flight, int bursts) { super(l, owner, p.x, p.y, p.z, stack(flight, bursts)); }
    TRocket(Probe l, Entity owner, Vec3 p, int flight, int bursts, boolean angle) { super(l, stack(flight, bursts), owner, p.x, p.y, p.z, angle); }
    protected void onHitEntity(EntityHitResult r) { hits.add(entity(r)); super.onHitEntity(r); }
    protected void onHitBlock(BlockHitResult r) { hits.add(block(r)); super.onHitBlock(r); }
  }

  /** A rocket item as `CelebrateVillagersSurvivedRaid.getFirework` makes it: `bursts` red bursts. */
  static ItemStack stack(int flight, int bursts) {
    var rocket = new ItemStack(Items.FIREWORK_ROCKET);
    var explosions = new ArrayList<net.minecraft.world.item.component.FireworkExplosion>();
    for (int i = 0; i < bursts; i++)
      explosions.add(new net.minecraft.world.item.component.FireworkExplosion(net.minecraft.world.item.component.FireworkExplosion.Shape.BURST,
          it.unimi.dsi.fastutil.ints.IntList.of(11743532), it.unimi.dsi.fastutil.ints.IntList.of(), false, false));
    rocket.set(net.minecraft.core.component.DataComponents.FIREWORKS, new net.minecraft.world.item.component.Fireworks(flight, explosions));
    return rocket;
  }

  static String bits(double d) { return HexFormat.of().toHexDigits(Double.doubleToRawLongBits(d)); }
  static JsonArray bits(Vec3 v) { var a = new JsonArray(); a.add(bits(v.x)); a.add(bits(v.y)); a.add(bits(v.z)); return a; }

  static JsonObject state(Entity p) throws Exception {
    var o = new JsonObject();
    o.add("position", bits(p.position())); o.add("velocity", bits(p.getDeltaMovement()));
    o.addProperty("yaw", Float.floatToRawIntBits(p.getYRot())); o.addProperty("pitch", Float.floatToRawIntBits(p.getXRot()));
    o.addProperty("in_water", p.isInWater());
    if (p instanceof Arrow) o.addProperty("in_ground", (boolean)inGround.invoke(p));
    if (p instanceof Projectile) o.addProperty("left_owner", leftOwner.getBoolean(p));
    // A rocket's horizontal collision, which its next boost reads (VMC-044e6).
    if (p instanceof FireworkRocketEntity) o.addProperty("in_ground", p.horizontalCollision);
    // How long it burns, which the blocks on its way change (VMC-097h).
    o.addProperty("fire", Math.max(p.getRemainingFireTicks(), 0));
    return o;
  }

  static Method inGround; static Field leftOwner;

  record Block(int x, int y, int z, BlockState state) {}

  interface Factory { Entity make(Probe level) throws Exception; }

  /**
   * One flight: `kind` and its parameter as the kernel takes them, the
   * scene, zombies standing at `targets` (the first the owner when `owned`),
   * the projectile `factory` makes, for up to `ticks` ticks.
   */
  static JsonObject run(String name, String kind, double parameter, List<Block> blocks, List<Vec3> targets, boolean owned,
                        double border, Factory factory, int ticks) throws Exception {
    var level = (Probe)unsafe.allocateInstance(Probe.class);
    level.blocks = new HashMap<>(); level.entities = new ArrayList<>();
    MobTravelOracle.setFinal(ServerLevel.class, "players", level, new ArrayList<>());
    MobTravelOracle.setFinal(net.minecraft.world.level.Level.class, "soundSeedGenerator", level, RandomSource.create(2L));
    level.rules = new GameRules(FeatureFlagSet.of());
    level.sources = (DamageSources)unsafe.allocateInstance(Sources.class);
    level.border = new WorldBorder();
    if (border > 0) level.border.setSize(border);
    level.env = net.minecraft.world.attribute.EnvironmentAttributeSystem.builder().build();
    level.server = (Server)unsafe.allocateInstance(Server.class);
    level.server.subscribers = new net.minecraft.util.debug.ServerDebugSubscribers(level.server);
    for (var b : blocks) level.blocks.put(new BlockPos(b.x, b.y, b.z), b.state);
    var zombies = new ArrayList<Target>();
    for (var t : targets) {
      var z = new Target(level); z.setSilent(true); z.snapTo(t.x, t.y, t.z, 0, 0);
      zombies.add(z); level.entities.add(z);
    }
    var p = factory.make(level);
    p.setSilent(true);
    if (owned && p instanceof Projectile projectile) projectile.setOwner(zombies.get(0));
    // The draws a tick may take (a border deflection's turn), seeded.
    MobTravelOracle.setFinal(Entity.class, "random", p, RandomSource.create(7L));
    var twin = RandomSource.create(7L);
    var random = new JsonArray(); for (int i = 0; i < 3; i++) random.add(Float.floatToRawIntBits(twin.nextFloat()));
    var out = new JsonObject();
    out.addProperty("name", name); out.addProperty("kind", kind); out.addProperty("parameter", bits(parameter));
    out.addProperty("width", Float.floatToRawIntBits(p.getBbWidth())); out.addProperty("height", Float.floatToRawIntBits(p.getBbHeight()));
    if (p instanceof EyeOfEnder) out.add("target", bits((Vec3)MobTravelOracle.field(EyeOfEnder.class, "target").get(p)));
    // A rocket's lifetime (its constructor's draws) and explosions (VMC-044e6).
    if (p instanceof FireworkRocketEntity r) {
      out.addProperty("lifetime", MobTravelOracle.field(FireworkRocketEntity.class, "lifetime").getInt(r));
      var fw = r.getItem().get(net.minecraft.core.component.DataComponents.FIREWORKS);
      out.addProperty("explosions", fw == null ? 0 : fw.explosions().size());
      out.addProperty("angle", r.isShotAtAngle());
    }
    var bs = new JsonArray();
    for (var b : blocks) { var a = new JsonArray(); a.add(b.x); a.add(b.y); a.add(b.z); a.add(net.minecraft.world.level.block.Block.getId(b.state)); bs.add(a); }
    out.add("blocks", bs);
    var ts = new JsonArray();
    for (var z : zombies) {
      var o = new JsonObject(); o.addProperty("id", z.getId()); o.add("position", bits(z.position()));
      var b = z.getBoundingBox(); var a = new JsonArray();
      for (double v : new double[]{b.minX, b.minY, b.minZ, b.maxX, b.maxY, b.maxZ}) a.add(bits(v));
      o.add("box", a); ts.add(o);
    }
    out.add("targets", ts);
    out.add("owner", owned ? new JsonPrimitive(zombies.get(0).getId()) : JsonNull.INSTANCE);
    if (border > 0) {
      var a = new JsonArray();
      for (double v : new double[]{level.border.getMinX(), level.border.getMinZ(), level.border.getMaxX(), level.border.getMaxZ()}) a.add(bits(v));
      out.add("border", a);
    }
    out.add("random", random);
    out.add("start", state(p));
    var trace = new JsonArray();
    // Until it leaves the scene (a flight past its edge or below it falls on).
    for (int t = 0; t < ticks && !p.isRemoved() && Math.abs(p.getX()) < 14 && Math.abs(p.getZ()) < 14 && p.getY() > 56; t++) {
      hits.clear(); hurts.clear();
      var before = new HashMap<>(level.blocks); level.splashes = 0;
      p.setOldPosAndRot(); p.tickCount++; p.tick();
      var row = state(p);
      row.addProperty("splashes", level.splashes);
      var doused = new JsonArray();
      for (var b : blocks) {
        var at = new BlockPos(b.x, b.y, b.z);
        if (level.blocks.get(at) != before.get(at)) { var a = new JsonArray(); a.add(b.x); a.add(b.y); a.add(b.z); doused.add(a); }
      }
      row.add("doused", doused);
      level.blocks.clear(); level.blocks.putAll(before);
      var h = new JsonArray(); for (var e : hits) h.add(e); row.add("hits", h);
      if (p instanceof FireworkRocketEntity) { var hu = new JsonArray(); for (var e : hurts) hu.add(e); row.add("hurts", hu); }
      row.addProperty("removed", p.isRemoved());
      trace.add(row);
    }
    out.add("ticks", trace);
    return out;
  }

  /** A living body that glides at `look` with a rocket on it (VMC-046e). */
  static class TGlider extends Target {
    TGlider(Probe level) { super(level); }
    public boolean isFallFlying() { return true; }
  }

  /**
   * A rocket attached to a glider flying at `velocity`, looking at
   * `yaw`/`pitch`, which goes where its own (boosted) velocity takes it: each
   * tick the glider's velocity after the rocket's push and the rocket.
   */
  static JsonObject pull(Vec3 velocity, float yaw, float pitch, int flight, int bursts, List<Block> blocks) throws Exception {
    var level = (Probe)unsafe.allocateInstance(Probe.class);
    level.blocks = new HashMap<>(); level.entities = new ArrayList<>();
    level.rules = new GameRules(FeatureFlagSet.of());
    level.sources = (DamageSources)unsafe.allocateInstance(Sources.class);
    level.border = new WorldBorder();
    level.env = net.minecraft.world.attribute.EnvironmentAttributeSystem.builder().build();
    level.server = (Server)unsafe.allocateInstance(Server.class);
    level.server.subscribers = new net.minecraft.util.debug.ServerDebugSubscribers(level.server);
    for (var b : blocks) level.blocks.put(new BlockPos(b.x, b.y, b.z), b.state);
    var glider = new TGlider(level); glider.setSilent(true); glider.snapTo(.5, 80, .5, yaw, pitch); glider.setDeltaMovement(velocity);
    level.entities.add(glider);
    var rocket = new FireworkRocketEntity(level, stack(flight, bursts), glider) {
      protected void onHitBlock(BlockHitResult r) { hits.add(block(r)); super.onHitBlock(r); }
    };
    rocket.setSilent(true);
    var out = new JsonObject();
    out.addProperty("yaw", Float.floatToRawIntBits(yaw)); out.addProperty("pitch", Float.floatToRawIntBits(pitch));
    out.addProperty("lifetime", MobTravelOracle.field(FireworkRocketEntity.class, "lifetime").getInt(rocket));
    out.addProperty("bursts", bursts); out.addProperty("id", glider.getId());
    out.addProperty("width", Float.floatToRawIntBits(rocket.getBbWidth())); out.addProperty("height", Float.floatToRawIntBits(rocket.getBbHeight()));
    var bs = new JsonArray();
    for (var b : blocks) { var a = new JsonArray(); a.add(b.x); a.add(b.y); a.add(b.z); a.add(net.minecraft.world.level.block.Block.getId(b.state)); bs.add(a); }
    out.add("blocks", bs);
    out.add("start", state(rocket));
    var trace = new JsonArray();
    for (int t = 0; t < 80 && !rocket.isRemoved(); t++) {
      hits.clear(); hurts.clear();
      var row = new JsonObject();
      row.add("before", state(glider));
      var b = glider.getBoundingBox(); var box = new JsonArray();
      for (double v : new double[]{b.minX, b.minY, b.minZ, b.maxX, b.maxY, b.maxZ}) box.add(bits(v));
      row.add("box", box);
      rocket.setOldPosAndRot(); rocket.tickCount++; rocket.tick();
      row.add("after", state(glider)); row.add("rocket", state(rocket));
      var h = new JsonArray(); for (var e : hits) h.add(e); row.add("hits", h);
      var hu = new JsonArray(); for (var e : hurts) hu.add(e); row.add("hurts", hu);
      row.addProperty("removed", rocket.isRemoved());
      trace.add(row);
      glider.setPos(glider.position().add(glider.getDeltaMovement()));
    }
    out.add("ticks", trace);
    return out;
  }

  static List<Block> floor(int y, int radius, BlockState state) {
    var out = new ArrayList<Block>();
    for (int x = -radius; x <= radius; x++) for (int z = -radius; z <= radius; z++) out.add(new Block(x, y, z, state));
    return out;
  }

  static List<Block> scene(String name) {
    var stone = Blocks.STONE.defaultBlockState();
    var out = new ArrayList<>(floor(63, 12, stone));
    switch (name) {
      case "wall" -> { for (int y = 64; y < 72; y++) for (int z = -12; z <= 12; z++) out.add(new Block(8, y, z, stone)); }
      case "slab" -> { for (int z = -12; z <= 12; z++) out.add(new Block(6, 64, z, Blocks.STONE_SLAB.defaultBlockState())); }
      case "pool" -> {
        for (int x = 2; x <= 12; x++) for (int z = -12; z <= 12; z++) {
          out.add(new Block(x, 62, z, stone));
          out.add(new Block(x, 63, z, Blocks.WATER.defaultBlockState()));
          out.add(new Block(x, 64, z, Blocks.WATER.defaultBlockState()));
        }
      }
      // Water flowing east, one level lower per block.
      case "current" -> {
        for (int x = 0; x <= 7; x++) for (int z = -2; z <= 2; z++)
          out.add(new Block(x, 64, z, Blocks.WATER.defaultBlockState().setValue(LiquidBlock.LEVEL, x)));
      }
      // Floor bells across the path: facing north (struck on their sides,
      // they stay still) or east (struck on their faces, they ring).
      case "bell_north", "bell_east" -> {
        var bell = Blocks.BELL.defaultBlockState().setValue(net.minecraft.world.level.block.BellBlock.FACING,
            name.equals("bell_north") ? net.minecraft.core.Direction.NORTH : net.minecraft.core.Direction.EAST);
        for (int y = 64; y < 67; y++) for (int z = -12; z <= 12; z++) out.add(new Block(5, y, z, bell));
      }
      // A ceiling at 68 and a wall west of the start (VMC-044e6: a rocket's
      // explosion does not reach behind it).
      case "ceiling" -> {
        for (int x = -12; x <= 12; x++) for (int z = -12; z <= 12; z++) out.add(new Block(x, 68, z, stone));
        for (int y = 64; y < 68; y++) for (int z = -12; z <= 12; z++) out.add(new Block(-2, y, z, stone));
      }
      // What acts on what flies through it (VMC-097h): a wall of each, two
      // blocks thick, and a pool of bubble columns with water over some.
      case "fire", "lava", "powder", "cauldrons", "honey", "web" -> {
        var state = switch (name) {
          case "fire" -> Blocks.FIRE.defaultBlockState();
          case "lava" -> Blocks.LAVA.defaultBlockState();
          case "powder" -> Blocks.POWDER_SNOW.defaultBlockState();
          case "cauldrons" -> Blocks.WATER_CAULDRON.defaultBlockState().setValue(net.minecraft.world.level.block.LayeredCauldronBlock.LEVEL, 3);
          case "honey" -> Blocks.HONEY_BLOCK.defaultBlockState();
          default -> Blocks.COBWEB.defaultBlockState();
        };
        int top = name.equals("cauldrons") ? 65 : 70;
        for (int x = 3; x <= 4; x++) for (int y = 64; y < top; y++) for (int z = -12; z <= 12; z++)
          // A honey wall with a gap to slide down.
          if (!name.equals("honey") || z != 0) out.add(new Block(x, y, z, state));
      }
      case "bubbles_up", "bubbles_down" -> {
        var column = Blocks.BUBBLE_COLUMN.defaultBlockState().setValue(net.minecraft.world.level.block.BubbleColumnBlock.DRAG_DOWN, name.equals("bubbles_down"));
        for (int x = -2; x <= 12; x++) for (int z = -12; z <= 12; z++) for (int y = 64; y <= 67; y++)
          out.add(new Block(x, y, z, column));
      }
      default -> {}
    }
    return out;
  }

  static Vec3 v(double x, double y, double z) { return new Vec3(x, y, z); }

  public static void main(String[] args) throws Exception {
    SharedConstants.tryDetectVersion(); Bootstrap.bootStrap();
    net.minecraft.core.registries.BuiltInRegistries.DATA_COMPONENT_INITIALIZERS.build(net.minecraft.data.registries.VanillaRegistries.createWorldLookup()).forEach(c -> c.apply());
    try (var resources = new net.minecraft.server.packs.resources.MultiPackResourceManager(net.minecraft.server.packs.PackType.SERVER_DATA,
        List.of(net.minecraft.server.packs.repository.ServerPacksSource.createVanillaPackSource().fullResources()))) {
      MobTravelOracle.bind(resources, net.minecraft.core.registries.BuiltInRegistries.BLOCK);
      MobTravelOracle.bind(resources, net.minecraft.core.registries.BuiltInRegistries.FLUID);
      MobTravelOracle.bind(resources, net.minecraft.core.registries.BuiltInRegistries.ENTITY_TYPE);
      MobTravelOracle.bind(resources, net.minecraft.core.registries.BuiltInRegistries.ITEM);
    }
    unsafe = (sun.misc.Unsafe)MobTravelOracle.field(sun.misc.Unsafe.class, "theUnsafe").get(null);
    MobTravelOracle.unsafe = unsafe;
    inGround = net.minecraft.world.entity.projectile.arrow.AbstractArrow.class.getDeclaredMethod("isInGround"); inGround.setAccessible(true);
    leftOwner = MobTravelOracle.field(Projectile.class, "leftOwner");
    var cases = new JsonArray();
    var start = v(.5, 65.5, .5);
    // Arrows from a bow's full draw (power 3) and weaker, into the floor, a
    // wall, a slab, water, a current and bells (VMC-044e5), at a zombie, straight up, and at a
    // world border; the shooter stands at the start (the arrow leaves it).
    var shots = List.of(v(1, 0.1, 0), v(1, -0.3, 0.2), v(0.4, 1, -0.1), v(1, 0.05, 1), v(0, 1, 0), v(-1, -0.6, 0.3));
    for (var scene : List.of("floor", "wall", "slab", "pool", "current", "bell_north", "bell_east"))
      for (var dir : shots)
        for (float power : new float[]{3.0f, 1.2f}) {
          var d = dir; var pw = power;
          cases.add(run("arrow_" + scene, "arrow", 0.05, scene(scene), List.of(v(.5, 64, .5)), true, 0, l -> {
            var a = new TArrow(l, start); a.shoot(d.x, d.y, d.z, pw, 0); return a; }, 140));
        }
    for (var dir : List.of(v(1, 0.02, 0), v(1, 0.1, 0.05), v(1, -0.05, 0)))
      cases.add(run("arrow_zombie", "arrow", 0.05, scene("floor"), List.of(v(.5, 64, .5), v(7.5, 64, .5), v(9.5, 64, .9)), true, 0, l -> {
        var a = new TArrow(l, start); a.shoot(dir.x, dir.y, dir.z, 3.0f, 0); return a; }, 40));
    cases.add(run("arrow_border", "arrow", 0.05, scene("floor"), List.of(v(.5, 64, .5)), true, 16, l -> {
      var a = new TArrow(l, start); a.shoot(1, 0.15, 0.1, 2.0f, 0); return a; }, 60));
    // Thrown items (power 1.5; potions 0.5 with gravity 0.05).
    for (var scene : List.of("floor", "wall", "pool", "current"))
      for (var dir : shots) {
        cases.add(run("snowball_" + scene, "throwable", 0.03, scene(scene), List.of(v(.5, 64, .5)), true, 0, l -> {
          var s = new TSnowball(l, start); s.shoot(dir.x, dir.y, dir.z, 1.5f, 0); return s; }, 120));
        cases.add(run("potion_" + scene, "throwable", 0.05, scene(scene), List.of(v(.5, 64, .5)), true, 0, l -> {
          var s = new TPotion(l, start); s.shoot(dir.x, dir.y, dir.z, 0.5f, 0); return s; }, 120));
      }
    for (var dir : List.of(v(1, 0, 0), v(1, 0.05, 0.02)))
      cases.add(run("snowball_zombie", "throwable", 0.03, scene("floor"), List.of(v(.5, 64, .5), v(6.5, 64, .5)), true, 0, l -> {
        var s = new TSnowball(l, start); s.shoot(dir.x, dir.y, dir.z, 1.5f, 0); return s; }, 40));
    var balls = new JsonArray();
    for (var dir : shots)
      cases.add(run("ice_ball_wall", "throwable", 0.03, scene("wall"), List.of(v(.5, 64, .5)), true, 0, l -> {
        var s = new TIceBall(l, start); s.shoot(dir.x, dir.y, dir.z, 1.5f, 0); return s; }, 120));
    for (var dir : List.of(v(1, 0, 0), v(1, 0.05, 0.02)))
      cases.add(run("ice_ball_zombie", "throwable", 0.03, scene("floor"), List.of(v(.5, 64, .5), v(6.5, 64, .5)), true, 0, l -> {
        // What an ice ball's hit does by its speed.
        for (double speed : new double[]{0, .01, .3, .76, .77, 1, 1.5, 1.54, 1.6, 2.4, 9.99, 1e4, 1e30}) {
          var b = new TIceBall(l, start); b.setDeltaMovement(dir.normalize().scale(speed));
          var row = new JsonObject(); row.add("velocity", bits(b.getDeltaMovement())); row.addProperty("damage", b.damage(l.entities.get(1))); balls.add(row);
        }
        var s = new TIceBall(l, start); s.shoot(dir.x, dir.y, dir.z, 1.5f, 0); return s; }, 40));
    // A llama's spit (VMC-046c1), past zombies, into blocks and water, and from inside a block.
    for (var scene : List.of("floor", "wall", "slab", "pool", "current"))
      for (var dir : shots)
        cases.add(run("spit_" + scene, "spit", 0.06, scene(scene), List.of(v(.5, 64, .5)), true, 0, l -> {
          var s = new TSpit(l); s.setPos(start); s.shoot(dir.x, dir.y, dir.z, 1.5f, 0); return s; }, 120));
    for (var dir : List.of(v(1, 0, 0), v(1, 0.15, 0.02), v(1, 0.1, 0.12)))
      cases.add(run("spit_zombie", "spit", 0.06, scene("floor"), List.of(v(.5, 64, .5), v(4.5, 64, .5), v(6.5, 64, .9), v(7.2, 64, 1.1)), true, 0, l -> {
        var s = new TSpit(l); s.setPos(start); s.shoot(dir.x, dir.y, dir.z, 1.5f, 0); return s; }, 40));
    for (var at : List.of(v(8.5, 66.5, .5), v(8.5, 66.95, .5), v(8.02, 66.5, .5)))
      cases.add(run("spit_inside", "spit", 0.06, scene("wall"), List.of(v(.5, 64, .5)), true, 0, l -> {
        var s = new TSpit(l); s.setPos(at); s.shoot(0, 0.1, 1, 0.05f, 0); return s; }, 40));
    // Fireballs, accelerating along their direction.
    var aims = List.of(v(1, 0, 0), v(1, -0.2, 0.3), v(0.2, -1, 0.1), v(1, 0.4, -0.5));
    for (var scene : List.of("floor", "wall", "pool"))
      for (var dir : aims) {
        cases.add(run("small_fireball_" + scene, "hurting", 0.1, scene(scene), List.of(v(.5, 64, .5)), true, 0,
          l -> new TSmall(l, start, dir), 80));
        cases.add(run("fireball_" + scene, "hurting", 0.1, scene(scene), List.of(v(.5, 64, .5)), true, 0, l -> {
          var f = new TLarge(l); f.setPos(start); f.setDeltaMovement(dir.normalize().scale(0.1)); return f; }, 80));
        cases.add(run("dragon_fireball_" + scene, "hurting", 0.1, scene(scene), List.of(v(.5, 64, .5)), true, 0, l -> {
          var f = new TDragon(l); f.setPos(start); f.setDeltaMovement(dir.normalize().scale(0.1)); return f; }, 80));
      }
    // A wither's skulls (VMC-045b2a): a blue one keeps less of its speed.
    for (var blue : List.of(false, true))
      for (var scene : List.of("floor", "wall", "pool"))
        for (var dir : aims)
          cases.add(run((blue ? "blue_skull_" : "skull_") + scene, blue ? "blue_skull" : "hurting", 0.1, scene(scene),
            List.of(v(.5, 64, .5)), true, 0, l -> {
              var f = new TSkull(l, blue); f.setPos(start); f.setDeltaMovement(dir.normalize().scale(0.1)); return f; }, 80));
    cases.add(run("fireball_zombie", "hurting", 0.1, scene("floor"), List.of(v(-5.5, 64, .5), v(6.5, 64, .5)), true, 0, l -> {
      var f = new TLarge(l); f.setPos(start); f.setDeltaMovement(v(0.1, 0, 0)); return f; }, 60));
    // Wind charges (VMC-043m5): a player's throw and a breeze's shot, one
    // struck back by a player (it accelerates).
    for (var scene : List.of("floor", "wall", "slab", "pool", "current", "bell_north"))
      for (var dir : shots) {
        cases.add(run("wind_charge_" + scene, "wind", 0, scene(scene), List.of(v(.5, 64, .5)), true, 0, l -> {
          var w = new TWind(l); w.setPos(start); w.shoot(dir.x, dir.y, dir.z, 1.5f, 0); return w; }, 80));
        cases.add(run("breeze_wind_charge_" + scene, "wind", 0, scene(scene), List.of(v(.5, 64, .5)), true, 0, l -> {
          var w = new TBreezeWind(l); w.setPos(start); w.shoot(dir.x, dir.y, dir.z, 0.7f, 0); return w; }, 80));
      }
    for (var dir : List.of(v(1, 0, 0), v(1, -0.05, 0.04), v(1, 0.09, 0)))
      cases.add(run("wind_charge_zombie", "wind", 0, scene("floor"), List.of(v(.5, 64, .5), v(7.5, 64, .5)), true, 0, l -> {
        var w = new TWind(l); w.setPos(start); w.shoot(dir.x, dir.y, dir.z, 1.5f, 0); return w; }, 40));
    cases.add(run("wind_charge_struck", "wind", 0.1, scene("pool"), List.of(v(.5, 64, .5)), true, 0, l -> {
      var w = new TWind(l); w.setPos(start); w.accelerationPower = 0.1; w.setDeltaMovement(v(0.2, -0.05, 0.1)); return w; }, 80));
    // Eyes of ender toward a near and a far point, over land and water.
    for (var scene : List.of("floor", "pool"))
      for (var target : List.of(v(5, 70, 3), v(200, 30, -80), v(-3, 20, 0.5))) {
        cases.add(run("eye_" + scene, "eye", 0, scene(scene), List.of(), false, 0, l -> {
          var e = new EyeOfEnder(l, start.x, start.y, start.z); e.signalTo(target); return e; }, 80));
      }
    // Firework rockets (VMC-044e6): a celebrating villager's, straight up
    // from its eyes with each flight; with and without bursts under a
    // ceiling, zombies round it (one behind a wall, one beyond 5 blocks);
    // and one shot at angle into a zombie with others near.
    for (int flight = 0; flight <= 2; flight++) {
      int f = flight;
      cases.add(run("rocket_up", "rocket", 0, scene("floor"), List.of(v(.5, 64, .5)), true, 0,
        l -> new TRocket(l, l.entities.get(0), v(.5, 65.62, .5), f, 1), 80));
    }
    var round = List.of(v(.5, 64, .5), v(2.5, 64, 1.5), v(-3.5, 64, .5), v(.5, 64, 4.2), v(6.5, 64, .5));
    for (int bursts = 0; bursts <= 2; bursts++) {
      int b = bursts;
      cases.add(run("rocket_ceiling", "rocket", 0, scene("ceiling"), round, true, 0,
        l -> new TRocket(l, l.entities.get(0), v(.5, 65.62, .5), 1, b), 80));
    }
    cases.add(run("rocket_zombie", "rocket", 0, scene("floor"), List.of(v(.5, 64, .5), v(6.5, 64, .5), v(8.5, 64, 2.5), v(9.5, 64, -3.5)), true, 0, l -> {
      var r = new TRocket(l, l.entities.get(0), v(.5, 65.35, .5), 1, 2, true); r.shoot(1, 0, 0, 1.6f, 0); return r; }, 40));
    // Through what acts on them (VMC-097h), some burning as they start.
    for (var scene : List.of("fire", "lava", "powder", "cauldrons", "honey", "web", "bubbles_up", "bubbles_down"))
      for (var dir : List.of(v(1, 0.1, 0), v(1, -0.12, 0.2), v(0.4, 1, -0.1), v(0.1, -0.2, 0), v(0.02, 0.05, 0)))
        for (int burning : new int[]{0, 100}) {
          var way = List.of(v(.5, 64, .5));
          cases.add(run("arrow_" + scene, "arrow", 0.05, scene(scene), way, true, 0, l -> {
            var a = new TArrow(l, start); a.shoot(dir.x, dir.y, dir.z, 1.6f, 0); a.setRemainingFireTicks(burning); return a; }, 60));
          cases.add(run("snowball_" + scene, "throwable", 0.03, scene(scene), way, true, 0, l -> {
            var s = new TSnowball(l, start); s.shoot(dir.x, dir.y, dir.z, 0.9f, 0); s.setRemainingFireTicks(burning); return s; }, 60));
          cases.add(run("pearl_" + scene, "pearl", 0.03, scene(scene), way, true, 0, l -> {
            var s = new TPearl(l, start); s.shoot(dir.x, dir.y, dir.z, 0.9f, 0); s.setRemainingFireTicks(burning); return s; }, 60));
          cases.add(run("small_fireball_" + scene, "hurting", 0.1, scene(scene), way, true, 0, l -> new TSmall(l, start, dir), 60));
          cases.add(run("dragon_fireball_" + scene, "hurting", 0.1, scene(scene), way, true, 0, l -> {
            var f = new TDragon(l); f.setPos(start); f.setDeltaMovement(dir.normalize().scale(0.1)); f.setRemainingFireTicks(burning); return f; }, 60));
          cases.add(run("wind_charge_" + scene, "wind", 0, scene(scene), way, true, 0, l -> {
            var w = new TWind(l); w.setPos(start); w.shoot(dir.x, dir.y, dir.z, 0.6f, 0); w.setRemainingFireTicks(burning); return w; }, 60));
          cases.add(run("rocket_" + scene, "rocket", 0, scene(scene), way, true, 0, l -> {
            var r = new TRocket(l, l.entities.get(0), start, 1, 0, true); r.shoot(dir.x, dir.y, dir.z, 0.8f, 0); r.setRemainingFireTicks(burning); return r; }, 40));
        }
    // Rockets that push a glider (VMC-046e): up, ahead and down, burning out
    // in the air, against a wall with and without bursts.
    var pulls = new JsonArray();
    for (float pitch : new float[]{-70, -12.5f, 0, 33}) for (float yaw : new float[]{0, 101.3f, -60})
      pulls.add(pull(v(.3, -.4, .9), yaw, pitch, 1, pitch > 0 ? 2 : 0, List.of()));
    var wall = new ArrayList<Block>();
    for (int x = -3; x <= 4; x++) for (int y = 70; y < 90; y++) wall.add(new Block(x, y, 9, Blocks.STONE.defaultBlockState()));
    for (int bursts : new int[]{0, 1, 3}) pulls.add(pull(v(0, 0, .5), 0, 0, 2, bursts, wall));
    var out = new JsonObject(); out.add("pulls", pulls); out.add("balls", balls); out.addProperty("version", Pin.VERSION);
    out.addProperty("server_sha1", Pin.SERVER_SHA1); out.add("cases", cases);
    Files.writeString(Path.of(args[0]), new Gson().toJson(out));
    int ticks = 0; for (var c : cases) ticks += c.getAsJsonObject().getAsJsonArray("ticks").size();
    System.out.println("PASS: " + cases.size() + " vanilla projectile flights, " + pulls.size() + " rockets pushing a glider, " + ticks + " ticks (arrows, thrown items, llama spit, fireballs, eyes of ender, firework rockets).");
  }
}
