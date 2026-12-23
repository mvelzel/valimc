import com.google.gson.*;
import java.lang.reflect.*;
import java.nio.file.*;
import java.util.*;
import java.util.function.Predicate;
import net.minecraft.SharedConstants;
import net.minecraft.core.*;
import net.minecraft.core.registries.*;
import net.minecraft.resources.ResourceKey;
import net.minecraft.server.Bootstrap;
import net.minecraft.server.level.*;
import net.minecraft.server.packs.*;
import net.minecraft.server.packs.repository.ServerPacksSource;
import net.minecraft.server.packs.resources.MultiPackResourceManager;
import net.minecraft.sounds.*;
import net.minecraft.tags.*;
import net.minecraft.world.effect.*;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.player.Player;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.entity.*;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.block.state.properties.PotentSulfurState;
import net.minecraft.world.level.gameevent.GameEvent;
import net.minecraft.world.level.material.FluidState;
import net.minecraft.world.phys.*;
import net.minecraft.world.phys.shapes.CollisionContext;

/**
 * Conduits and potent sulfur (VMC-045d): `ConduitBlockEntity.serverTick` over
 * random frames, with players around it; `PotentSulfurBlockEntity`'s tickers
 * over random columns of water, what its gas passes for every block state, and
 * whose eyes the gas reaches in random scenes.
 */
public class SpringsOracle {
  static final BlockPos AT = new BlockPos(8, 70, 8);

  static class Level extends ServerLevel {
    Map<BlockPos,BlockState> blocks; long time, seed; List<P> players; List<Entity> thrown; List<String> sounds; AABB seen; BlockState set; int events;
    private Level() { super(null,null,null,null,null,null,false,0L,List.of(),false); }
    public BlockState getBlockState(BlockPos p) { return blocks.getOrDefault(p, Blocks.AIR.defaultBlockState()); }
    public FluidState getFluidState(BlockPos p) { return getBlockState(p).getFluidState(); }
    public BlockEntity getBlockEntity(BlockPos p) { return null; }
    public int getHeight() { return 384; }
    public int getMinY() { return -64; }
    public long getGameTime() { return time; }
    public long getSeed() { return seed; }
    public boolean isClientSide() { return false; }
    public net.minecraft.util.RandomSource getRandom() { return net.minecraft.util.RandomSource.create(1); }
    public boolean setBlockAndUpdate(BlockPos p, BlockState s) { set = s; return true; }
    public void gameEvent(Holder<GameEvent> event, BlockPos p, GameEvent.Context c) { events++; }
    public void playSound(Entity except, BlockPos pos, SoundEvent sound, SoundSource source, float volume, float pitch) { sounds.add(sound.location().toString()); }
    @SuppressWarnings("unchecked")
    public <T extends Entity> List<T> getEntitiesOfClass(Class<T> type, AABB box) {
      return (List<T>)players.stream().filter(p -> p.getBoundingBox().intersects(box)).toList();
    }
    @SuppressWarnings("unchecked")
    public <T extends Entity> List<T> getEntitiesOfClass(Class<T> type, AABB box, Predicate<? super T> filter) {
      seen = box; return type == Entity.class ? (List<T>)thrown : List.of();
    }
  }

  static class P extends Player {
    List<MobEffectInstance> effects; Vec3 at; boolean wet;
    private P() { super(null, null); }
    public net.minecraft.world.level.GameType gameMode() { return net.minecraft.world.level.GameType.SURVIVAL; }
    public BlockPos blockPosition() { return BlockPos.containing(at); }
    public boolean isInWaterOrRain() { return wet; }
    public boolean addEffect(MobEffectInstance e, Entity source) { effects.add(e); return true; }
  }

  static class Thrown extends net.minecraft.world.entity.item.ItemEntity {
    Vec3 v;
    private Thrown() { super(null, null); }
    public Vec3 getDeltaMovement() { return v; }
    public void addDeltaMovement(Vec3 d) { v = v.add(d); }
    public boolean isPassenger() { return false; }
    public net.minecraft.world.level.Level level() { return LEVEL; }
  }
  static Level LEVEL;
  static sun.misc.Unsafe unsafe;

  static JsonArray box(AABB b) { var a = new JsonArray(); for (double v : new double[]{b.minX,b.minY,b.minZ,b.maxX,b.maxY,b.maxZ}) a.add(v); return a; }
  static JsonArray point(Vec3 p) { var a = new JsonArray(); a.add(p.x); a.add(p.y); a.add(p.z); return a; }
  static JsonArray cell(BlockPos p) { var a = new JsonArray(); a.add(p.getX()); a.add(p.getY()); a.add(p.getZ()); return a; }
  static JsonArray cells(Map<BlockPos,BlockState> blocks) { var a = new JsonArray(); blocks.forEach((p, s) -> { var row = cell(p); row.add(Block.getId(s)); a.add(row); }); return a; }
  static Method method(String name, Class<?>... types) throws Exception { var m = PotentSulfurBlockEntity.class.getDeclaredMethod(name, types); m.setAccessible(true); return m; }

  static <T> void bind(MultiPackResourceManager resources, ResourceKey<? extends Registry<T>> key, Registry<T> registry) throws Exception {
    var tags = TagLoader.loadTagsForRegistry(resources, key, (id, required) -> registry.get(id));
    var bind = Holder.Reference.class.getDeclaredMethod("bindTags", Collection.class); bind.setAccessible(true);
    var by = new HashMap<Holder<?>,Set<TagKey<T>>>();
    tags.forEach((tag, holders) -> holders.forEach(h -> by.computeIfAbsent(h, x -> new HashSet<>()).add(tag)));
    for (var h : registry.listElements().toList()) bind.invoke(h, by.getOrDefault(h, Set.of()));
  }

  static Level level() throws Exception {
    var level = (Level)unsafe.allocateInstance(Level.class);
    level.blocks = new HashMap<>(); level.sounds = new ArrayList<>(); level.players = new ArrayList<>(); level.thrown = new ArrayList<>();
    LEVEL = level;
    return level;
  }

  public static void main(String[] args) throws Exception {
    SharedConstants.tryDetectVersion(); Bootstrap.bootStrap();
    try (var resources = new MultiPackResourceManager(PackType.SERVER_DATA, List.of(ServerPacksSource.createVanillaPackSource().fullResources()))) {
      bind(resources, Registries.BLOCK, BuiltInRegistries.BLOCK);
      bind(resources, Registries.FLUID, BuiltInRegistries.FLUID);
      bind(resources, Registries.ENTITY_TYPE, BuiltInRegistries.ENTITY_TYPE);
    }
    var uf = sun.misc.Unsafe.class.getDeclaredField("theUnsafe"); uf.setAccessible(true); unsafe = (sun.misc.Unsafe)uf.get(null);
    var random = new Random(45_004);
    var out = new JsonObject();
    out.add("conduits", conduits(random));
    out.addProperty("passes", passes());
    out.add("sulfur", sulfur(random));
    out.add("gas", gas(random));
    Files.writeString(Path.of(args[0]), out.toString());
  }

  static JsonArray conduits(Random random) throws Exception {
    Block[] frame = {Blocks.PRISMARINE, Blocks.PRISMARINE_BRICKS, Blocks.DARK_PRISMARINE, Blocks.SEA_LANTERN};
    Block[] others = {Blocks.STONE, Blocks.WATER, Blocks.PRISMARINE_STAIRS, Blocks.AIR};
    var cases = new JsonArray();
    var tick = ConduitBlockEntity.class;
    for (int n = 0; n < 240; n++) {
      var level = level(); var c = new JsonObject();
      // Whole frames, sparse ones and some missing a cell or two of water.
      int gaps = n % 6 == 0 ? 0 : random.nextInt(100);
      boolean dry = n % 7 == 3;
      for (int x = -2; x <= 2; x++) for (int y = -2; y <= 2; y++) for (int z = -2; z <= 2; z++) {
        boolean shell = Math.max(Math.abs(x), Math.max(Math.abs(y), Math.abs(z))) == 2;
        BlockState s;
        if (shell) s = (random.nextInt(100) < gaps ? others[random.nextInt(others.length)] : frame[random.nextInt(frame.length)]).defaultBlockState();
        else if (random.nextInt(4) == 0) s = Blocks.OAK_FENCE.defaultBlockState().setValue(net.minecraft.world.level.block.state.properties.BlockStateProperties.WATERLOGGED, true);
        else s = Blocks.WATER.defaultBlockState().setValue(LiquidBlock.LEVEL, random.nextInt(3) == 0 ? random.nextInt(16) : 0);
        level.blocks.put(AT.offset(x, y, z), s);
      }
      level.blocks.put(AT, Blocks.CONDUIT.defaultBlockState());
      if (dry) level.blocks.put(AT.offset(random.nextInt(3) - 1, random.nextInt(3) - 1, 1), random.nextBoolean() ? Blocks.AIR.defaultBlockState() : Blocks.KELP.defaultBlockState());
      c.add("blocks", cells(level.blocks));
      var conduit = new ConduitBlockEntity(AT, Blocks.CONDUIT.defaultBlockState());
      var players = new JsonArray();
      for (int i = 0; i < 24; i++) {
        var p = (P)unsafe.allocateInstance(P.class); p.effects = new ArrayList<>(); p.wet = random.nextInt(5) > 0;
        double r = 16 * (1 + random.nextInt(6)) + (random.nextDouble() - .5) * 3, a = random.nextDouble() * Math.PI * 2, b = random.nextInt(3) == 0 ? 0 : (random.nextDouble() - .5) * Math.PI;
        p.at = new Vec3(8.5 + r * Math.cos(a) * Math.cos(b), 70.5 + r * Math.sin(b), 8.5 + r * Math.sin(a) * Math.cos(b));
        p.setBoundingBox(new AABB(p.at.x - .3, p.at.y, p.at.z - .3, p.at.x + .3, p.at.y + 1.8, p.at.z + .3));
        level.players.add(p);
      }
      level.time = 40; ConduitBlockEntity.serverTick(level, AT, Blocks.CONDUIT.defaultBlockState(), conduit);
      for (var p : level.players) {
        var row = new JsonObject(); row.add("at", point(p.at)); row.addProperty("wet", p.wet); var given = new JsonArray();
        for (var e : p.effects) { var a = new JsonArray(); a.add(BuiltInRegistries.MOB_EFFECT.getId(e.getEffect().value())); a.add(e.getDuration()); a.add(e.getAmplifier()); a.add(e.isAmbient()); a.add(e.isVisible()); a.add(e.showIcon()); given.add(a); }
        row.add("effects", given); row.addProperty("near", AT.closerThan(p.blockPosition(), 8)); players.add(row);
      }
      c.add("players", players);
      var f = ConduitBlockEntity.class.getDeclaredField("effectBlocks"); f.setAccessible(true);
      c.addProperty("size", ((List<?>)f.get(conduit)).size());
      c.addProperty("active", conduit.isActive()); c.addProperty("hunting", conduit.isHunting());
      if (level.seen != null) c.add("box", box(level.seen));
      var sounds = new JsonArray(); level.sounds.forEach(sounds::add); c.add("sounds", sounds);
      cases.add(c);
    }
    return cases;
  }

  // What the gas and a geyser pass, a digit a state.
  static String passes() throws Exception {
    var level = level(); var m = method("isGeyserPassableBlock", BlockState.class, net.minecraft.world.level.Level.class, BlockPos.class, CollisionContext.class);
    var out = new StringBuilder(); int count = Block.BLOCK_STATE_REGISTRY.size();
    for (int id = 0; id < count; id++) {
      var s = Block.stateById(id); level.blocks.put(AT, s);
      out.append((boolean)m.invoke(null, s, level, AT, CollisionContext.positionContext(AT.getY() - 1)) ? '1' : '0');
    }
    return out.toString();
  }

  static BlockState some(Random random, boolean high) {
    var logged = net.minecraft.world.level.block.state.properties.BlockStateProperties.WATERLOGGED;
    return switch (random.nextInt(high ? 14 : 9)) {
      case 0 -> Blocks.STONE.defaultBlockState();
      case 1 -> Blocks.KELP.defaultBlockState();
      case 2 -> Blocks.OAK_SIGN.defaultBlockState().setValue(logged, true);
      case 3 -> Blocks.OAK_SLAB.defaultBlockState().setValue(logged, true);
      case 4 -> Blocks.WATER.defaultBlockState().setValue(LiquidBlock.LEVEL, 1 + random.nextInt(8));
      case 5 -> Blocks.AIR.defaultBlockState();
      default -> high ? Blocks.AIR.defaultBlockState() : Blocks.WATER.defaultBlockState();
    };
  }

  static JsonArray sulfur(Random random) throws Exception {
    var cases = new JsonArray(); var kinds = PotentSulfurState.values();
    var find = method("findNoxiousGasSourceBlock", net.minecraft.world.level.Level.class, BlockPos.class);
    for (int n = 0; n < 3000; n++) {
      var level = level(); var c = new JsonObject();
      level.seed = n % 4 == 0 ? random.nextInt(100) : random.nextLong();
      var at = new BlockPos(random.nextInt(60_000_000) - 30_000_000, random.nextInt(300) - 60, random.nextInt(60_000_000) - 30_000_000);
      int deep = random.nextInt(6);
      var column = new JsonArray();
      for (int y = 1; y <= 24; y++) {
        var s = y <= deep ? (random.nextInt(8) == 0 ? some(random, false) : Blocks.WATER.defaultBlockState())
          : random.nextInt(10) == 0 ? some(random, true) : Blocks.AIR.defaultBlockState();
        level.blocks.put(at.above(y), s); column.add(Block.getId(s));
      }
      c.addProperty("seed", Long.toString(level.seed)); c.add("at", cell(at)); c.add("column", column);
      var source = (BlockPos)find.invoke(null, level, at);
      c.addProperty("depth", source == null ? -1 : source.getY() - at.getY() - 1);
      var kind = random.nextBoolean() ? PotentSulfurState.DORMANT : PotentSulfurState.ERUPTING;
      var state = Blocks.POTENT_SULFUR.defaultBlockState().setValue(PotentSulfurBlock.STATE, kind);
      var entity = new PotentSulfurBlockEntity(at, state);
      entity.waitingCountdown = random.nextInt(3) == 0 ? 1 + random.nextInt(4) : random.nextInt(2) - 1;
      c.addProperty("kind", kind.getSerializedName()); c.addProperty("before", entity.waitingCountdown);
      level.time = 20; PotentSulfurBlockEntity.SERVER_WAITING_COUNTDOWN_TICKER.tick(level, at, state, entity);
      c.addProperty("after", entity.waitingCountdown); c.addProperty("events", level.events);
      if (level.set != null) c.addProperty("next", level.set.getValue(PotentSulfurBlock.STATE).getSerializedName());
      var thrown = new JsonArray();
      for (int i = 0; i < 4; i++) {
        var e = (Thrown)unsafe.allocateInstance(Thrown.class);
        var type = Entity.class.getDeclaredField("type"); type.setAccessible(true); type.set(e, EntityTypes.ITEM);
        e.v = new Vec3(0, (random.nextDouble() - .5) * 2, 0); e.fallDistance = random.nextInt(4); level.thrown.add(e);
      }
      var before = level.thrown.stream().map(e -> new double[]{e.getDeltaMovement().y, e.fallDistance}).toList();
      PotentSulfurBlockEntity.LAUNCH_ENTITY_TICKER.tick(level, at, state, entity);
      if (level.seen != null) {
        c.add("box", box(level.seen));
        for (int i = 0; i < 4; i++) { var a = new JsonArray(); var e = level.thrown.get(i); for (double v : new double[]{before.get(i)[0], before.get(i)[1], e.getDeltaMovement().y, e.fallDistance}) a.add(v); thrown.add(a); }
      }
      c.add("thrown", thrown);
      level.seen = null; level.time = 10; PotentSulfurBlockEntity.SERVER_NAUSEA_EFFECT_TICKER.tick(level, at, state, entity);
      if (level.seen != null) c.add("cloud", box(level.seen));
      cases.add(c);
    }
    return cases;
  }

  static JsonArray gas(Random random) throws Exception {
    var cases = new JsonArray();
    for (int n = 0; n < 400; n++) {
      var level = level(); var c = new JsonObject();
      for (int x = -4; x <= 4; x++) for (int z = -4; z <= 4; z++) for (int y = -3; y <= 2; y++) {
        var s = random.nextInt(9) == 0 ? some(random, y >= 0) : y < 0 ? Blocks.WATER.defaultBlockState() : Blocks.AIR.defaultBlockState();
        if (!s.isAir()) level.blocks.put(AT.offset(x, y, z), s);
      }
      c.add("blocks", cells(level.blocks));
      var eyes = new JsonArray();
      for (int i = 0; i < 40; i++) {
        var eye = new Vec3(8.5 + (random.nextDouble() - .5) * 7, 70 + random.nextDouble() * (random.nextInt(4) == 0 ? 3 : 1) - (random.nextInt(6) == 0 ? 1 : 0), 8.5 + (random.nextDouble() - .5) * 7);
        var a = point(eye); a.add(PotentSulfurBlockEntity.canBeReachedByNoxiousGas(level, AT, eye)); eyes.add(a);
      }
      c.add("eyes", eyes); cases.add(c);
    }
    return cases;
  }
}
