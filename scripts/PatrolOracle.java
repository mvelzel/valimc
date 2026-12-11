import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.*;
import net.minecraft.core.registries.Registries;
import net.minecraft.resources.Identifier;
import net.minecraft.resources.ResourceKey;
import net.minecraft.util.RandomSource;
import net.minecraft.world.Difficulty;
import net.minecraft.world.DifficultyInstance;
import net.minecraft.world.attribute.EnvironmentAttributeSystem;
import net.minecraft.world.attribute.EnvironmentAttributes;
import net.minecraft.world.entity.Entity;
import net.minecraft.world.entity.EquipmentSlot;
import net.minecraft.world.entity.ai.village.poi.PoiManager;
import net.minecraft.world.entity.ai.village.poi.PoiTypes;
import net.minecraft.world.entity.monster.PatrollingMonster;
import net.minecraft.world.entity.raid.Raider;
import net.minecraft.world.level.Level;
import net.minecraft.world.level.block.Block;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.dimension.DimensionType;
import net.minecraft.world.level.levelgen.LegacyRandomSource;
import net.minecraft.world.level.levelgen.PatrolSpawner;

/**
 * Vanilla's `PatrolSpawner` (VMC-044d6) over NaturalSpawnOracle's scenes:
 * per case and seed one tick of a fresh spawner whose countdown is due, the
 * level random seeded. The spawner's own draws (its timer, the chance, the
 * player, the spot, the members' steps) come from one random; what the
 * pillagers' `finalizeSpawn` draws from `level.getRandom()` comes from
 * another, as ValiMC's mobs finish their spawn on their own random. The
 * clock drives the early-game timeline and the local difficulty (no time
 * inhabited); bells with a claimed ticket make villages in vanilla's
 * `PoiManager`. `fixtures OUT` writes per run the random before and after,
 * the countdown after and each pillager: its block, whether it leads,
 * patrols and wears the banner, and whether a leader's target is within 500
 * blocks of the origin at height 0 (`findPatrolTarget` runs before the
 * pillager is placed).
 */
public class PatrolOracle {
  static final int SEEDS = 60;
  static final String SPAWNER = PatrolSpawner.class.getName();

  /** The level random, split between the spawner's draws and everyone else's. */
  static class Split implements RandomSource {
    final RandomSource spawner, others;
    Split(RandomSource spawner, RandomSource others) { this.spawner = spawner; this.others = others; }
    RandomSource pick() {
      var caller = StackWalker.getInstance().walk(s -> s.map(StackWalker.StackFrame::getClassName)
          .filter(n -> !n.equals(Split.class.getName()) && !n.equals(RandomSource.class.getName())).findFirst()).orElse("");
      return caller.equals(SPAWNER) ? spawner : others;
    }
    public RandomSource fork() { return pick().fork(); }
    public net.minecraft.world.level.levelgen.PositionalRandomFactory forkPositional() { return pick().forkPositional(); }
    public void setSeed(long seed) { pick().setSeed(seed); }
    public int nextInt() { return pick().nextInt(); }
    public int nextInt(int bound) { return pick().nextInt(bound); }
    public long nextLong() { return pick().nextLong(); }
    public boolean nextBoolean() { return pick().nextBoolean(); }
    public float nextFloat() { return pick().nextFloat(); }
    public double nextDouble() { return pick().nextDouble(); }
    public double nextGaussian() { return pick().nextGaussian(); }
  }

  /** A probe with a clock, a sky darkening, villages and the patrol attribute's layers. */
  static class Probe extends NaturalSpawnOracle.Probe {
    long clock; PoiManager poi;
    public DifficultyInstance getCurrentDifficultyAt(BlockPos p) {
      var phase = env.getValue(EnvironmentAttributes.MOON_PHASE, p);
      return new DifficultyInstance(getDifficulty(), clock, 0L, DimensionType.MOON_BRIGHTNESS_PER_PHASE[phase.index()]);
    }
    public long getOverworldClockTime() { return clock; }
    public PoiManager getPoiManager() { return poi; }
  }

  static Probe probe(NaturalSpawnOracle.Scene scene, long clock, List<int[]> bells) throws Exception {
    var level = NaturalSpawnOracle.probe(scene, Probe.class);
    level.clock = clock;
    NaturalSpawnOracle.field(Level.class, "skyDarken").setInt(level, scene.darken);
    net.minecraft.world.clock.ClockManager clocks = c -> new net.minecraft.world.clock.ClockInstance() {
      public long totalTicks() { return clock; }
      public float partialTick() { return 0; }
      public float rate() { return 1; }
      public boolean isPaused() { return false; }
    };
    var builder = EnvironmentAttributeSystem.builder().addConstantLayer(level.dimensionType.value().attributes());
    NaturalSpawnOracle.addBiome(builder, EnvironmentAttributes.CAN_PILLAGER_PATROL_SPAWN, level.biome);
    for (var t : level.dimensionType.value().timelines()) builder.addTimelineLayer(t, clocks);
    level.env = builder.build();
    level.poi = poiManager(level);
    var meeting = NaturalSpawnOracle.registries.lookupOrThrow(Registries.POINT_OF_INTEREST_TYPE).getOrThrow(PoiTypes.MEETING);
    for (int[] b : bells) {
      var pos = new BlockPos(b[0], b[1], b[2]);
      level.poi.add(pos, meeting);
      if (level.poi.take(t -> t.is(PoiTypes.MEETING), (t, p) -> p.equals(pos), pos, 1).isEmpty())
        throw new IllegalStateException("bell not claimed");
    }
    return level;
  }

  /** Vanilla's `PoiManager` in memory, every section of the scene's chunks loaded and empty. */
  static PoiManager poiManager(Probe level) throws Exception {
    var u = NaturalSpawnOracle.unsafe;
    var poi = (PoiManager) u.allocateInstance(PoiManager.class);
    var storage = net.minecraft.world.level.chunk.storage.SectionStorage.class;
    var map = new it.unimi.dsi.fastutil.longs.Long2ObjectOpenHashMap<Optional<Object>>();
    for (int cx = -8; cx <= 8; cx++) for (int cz = -8; cz <= 8; cz++) for (int sy = -4; sy < 20; sy++)
      map.put(SectionPos.asLong(cx, sy, cz), Optional.empty());
    NaturalSpawnOracle.setFinal(storage, "storage", poi, map);
    NaturalSpawnOracle.setFinal(storage, "dirtyChunks", poi, new it.unimi.dsi.fastutil.longs.LongLinkedOpenHashSet());
    NaturalSpawnOracle.setFinal(storage, "loadedChunks", poi, new it.unimi.dsi.fastutil.longs.LongOpenHashSet());
    NaturalSpawnOracle.setFinal(storage, "pendingLoads", poi, new it.unimi.dsi.fastutil.longs.Long2ObjectOpenHashMap<>());
    NaturalSpawnOracle.setFinal(storage, "loadLock", poi, new Object());
    java.util.function.Function<Runnable, net.minecraft.world.entity.ai.village.poi.PoiSection> factory = net.minecraft.world.entity.ai.village.poi.PoiSection::new;
    NaturalSpawnOracle.setFinal(storage, "factory", poi, factory);
    NaturalSpawnOracle.setFinal(storage, "levelHeightAccessor", poi, level);
    NaturalSpawnOracle.setFinal(PoiManager.class, "loadedChunks", poi, new it.unimi.dsi.fastutil.longs.LongOpenHashSet());
    var trackerClass = Class.forName("net.minecraft.world.entity.ai.village.poi.PoiManager$DistanceTracker");
    var make = trackerClass.getDeclaredConstructor(PoiManager.class);
    make.setAccessible(true);
    NaturalSpawnOracle.setFinal(PoiManager.class, "distanceTracker", poi, make.newInstance(poi));
    return poi;
  }

  record Case(NaturalSpawnOracle.Scene scene, long clock, List<int[]> bells) {}

  static JsonObject run(Case c) throws Exception {
    var runs = new JsonArray();
    int spawned = 0;
    for (int seed = 1; seed <= SEEDS; seed++) {
      var level = probe(c.scene, c.clock, c.bells);
      var random = new LegacyRandomSource(seed * 7919L + c.scene.name.hashCode());
      level.finalizeRandom = new Split(random, new LegacyRandomSource(seed));
      long start = NaturalSpawnOracle.seedOf(random);
      var spawner = new PatrolSpawner();
      NaturalSpawnOracle.field(PatrolSpawner.class, "nextTick").setInt(spawner, 1);
      spawner.tick(level, c.scene.difficulty != 0);
      var members = new JsonArray();
      for (Entity e : level.spawned) {
        var m = (PatrollingMonster) e;
        var row = new JsonArray();
        row.add(e.getBlockX()); row.add(e.getBlockY()); row.add(e.getBlockZ());
        row.add(m.isPatrolLeader());
        row.add((boolean) NaturalSpawnOracle.field(PatrollingMonster.class, "patrolling").get(m));
        row.add(((Raider) m).isCaptain());
        var target = m.getPatrolTarget();
        row.add(target == null ? !m.isPatrolLeader()
            : target.getY() == 0 && Math.abs(target.getX()) <= 500 && Math.abs(target.getZ()) <= 500);
        members.add(row);
      }
      spawned += level.spawned.size();
      var run = new JsonArray();
      run.add(start); run.add(NaturalSpawnOracle.seedOf(random));
      run.add(NaturalSpawnOracle.field(PatrolSpawner.class, "nextTick").getInt(spawner));
      run.add(members);
      runs.add(run);
    }
    var o = c.scene.json();
    o.addProperty("clock", c.clock);
    var bells = new JsonArray();
    for (int[] b : c.bells) { var a = new JsonArray(); for (int v : b) a.add(v); bells.add(a); }
    o.add("bells", bells);
    o.addProperty("bell_state", Block.getId(Blocks.BELL.defaultBlockState()));
    o.add("runs", runs);
    System.err.println(c.scene.name + ": " + spawned + " pillagers in " + SEEDS + " ticks");
    return o;
  }

  static NaturalSpawnOracle.Scene plains(String name, String biome, int difficulty, int darken) {
    var s = new NaturalSpawnOracle.Scene(name, "minecraft:overworld", biome);
    s.difficulty = difficulty; s.darken = darken;
    s.ground(64, Blocks.GRASS_BLOCK, Blocks.DIRT);
    s.player(8.5, 65, 8.5);
    return s;
  }

  static void fixtures(Path out) throws Exception {
    long late = 200_000L;
    var cases = new ArrayList<Case>();
    cases.add(new Case(plains("day", "minecraft:plains", 2, 0), late, List.of()));
    // Hard and later: larger patrols.
    cases.add(new Case(plains("hard_late", "minecraft:plains", 3, 0), 3_000_000L, List.of()));
    cases.add(new Case(plains("easy", "minecraft:plains", 1, 0), late, List.of()));
    cases.add(new Case(plains("peaceful", "minecraft:plains", 0, 0), late, List.of()));
    // The early game: no patrols before the overworld clock's 120000th tick.
    cases.add(new Case(plains("early_game", "minecraft:plains", 2, 0), 119_999L, List.of()));
    cases.add(new Case(plains("dusk", "minecraft:plains", 2, 4), late, List.of()));
    cases.add(new Case(plains("mushroom_fields", "minecraft:mushroom_fields", 2, 0), late, List.of()));
    // A claimed bell two sections away keeps patrols off; three away does not.
    var village = plains("village", "minecraft:plains", 2, 0);
    village.fill(40, 65, 8, 40, 65, 8, Blocks.BELL);
    cases.add(new Case(village, late, List.of(new int[]{40, 65, 8})));
    var far = plains("village_far", "minecraft:plains", 2, 0);
    far.fill(56, 65, 8, 56, 65, 8, Blocks.BELL);
    cases.add(new Case(far, late, List.of(new int[]{56, 65, 8})));
    // A spectator and a player: the drawn one must not spectate.
    var two = plains("spectator", "minecraft:plains", 3, 0);
    two.spectator(-20.5, 65, 30.5);
    cases.add(new Case(two, 1_500_000L, List.of()));
    // Glass and water where leaders fail and members are skipped, leaves
    // the surface ignores, and a lit corner.
    var mixed = plains("mixed_ground", "minecraft:plains", 3, 0);
    mixed.fill(-64, 64, -64, 8, 64, 8, Blocks.GLASS);
    mixed.fill(9, 64, -64, 79, 64, 8, Blocks.WATER);
    mixed.fill(-64, 70, 9, 8, 72, 79, Blocks.OAK_LEAVES);
    mixed.light(50, 66, 50, 15);
    cases.add(new Case(mixed, 2_400_000L, List.of()));
    var all = new JsonArray();
    for (var c : cases) all.add(run(c));
    var o = new JsonObject(); o.add("cases", all);
    Files.writeString(out, o.toString());
    System.out.println("PASS: " + all.size() + " vanilla patrol spawner cases of " + SEEDS + " ticks each.");
  }

  public static void main(String[] args) throws Exception {
    net.minecraft.SharedConstants.tryDetectVersion();
    net.minecraft.server.Bootstrap.bootStrap();
    NaturalSpawnOracle.unsafe = (sun.misc.Unsafe) NaturalSpawnOracle.field(sun.misc.Unsafe.class, "theUnsafe").get(null);
    NaturalSpawnOracle.registries = WorldgenFactsOracle.loadRegistries(List.of());
    switch (args[0]) {
      case "fixtures" -> fixtures(Path.of(args[1]));
      default -> throw new IllegalArgumentException(args[0]);
    }
  }
}
