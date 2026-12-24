import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import java.util.function.Consumer;
import net.minecraft.core.BlockPos;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.ai.goal.GoalSelector;
import net.minecraft.world.entity.animal.bee.Bee;
import net.minecraft.world.entity.player.Player;
import net.minecraft.world.attribute.EnvironmentAttributeSystem;
import net.minecraft.world.attribute.EnvironmentAttributes;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.entity.BeehiveBlockEntity;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.block.state.properties.*;
import net.minecraft.world.phys.Vec3;

/**
 * Bees (VMC-043j1) ticking whole, in MobAiOracle's probe level and trace
 * format (`MobAiOracle.run`): wandering, pollinating, flying home and into
 * their hives, looking for new ones, growing crops, angry, stinging and
 * dying of it. `cases OUT` writes the traces `check_mob_ai.exs` replays.
 */
public class BeeOracle {
  /** What a scene sets on bee `index` before it ticks. */
  record Prep(int index, Consumer<Bee> set) {}

  /** From tick `tick` on it rains or not, and bees stay in their hives or not. */
  record Sky(int tick, boolean raining, boolean stay) {}

  /** Before tick `tick` the block at `at` becomes `state`. */
  record Change(int tick, BlockPos at, BlockState state) {}

  /** The bees each hive holds as the scene begins. */
  record Home(BlockPos at, int bees) {}

  static class Hive extends BeehiveBlockEntity {
    final Glade glade;
    Hive(Glade glade, BlockPos at, BlockState state) { super(at, state); this.glade = glade; setLevel(glade); }
    // A bee going in is recorded as that; its sound, the game event and which
    // flower the hive keeps are the hive's (VMC-043j2).
    public void addOccupant(Bee bee) {
      var o = new JsonObject(); o.add("enter_hive", MobAiOracle.at(getBlockPos()));
      glade.sounds.computeIfAbsent(bee, k -> new ArrayList<>()).add(o);
      var random = glade.getRandom();
      try {
        var field = net.minecraft.world.level.Level.class.getDeclaredField("random");
        MobAiOracle.unsafe.putObject(glade, MobAiOracle.unsafe.objectFieldOffset(field), net.minecraft.util.RandomSource.create(1));
        glade.current = null; glade.quiet = true;
        super.addOccupant(bee);
        MobAiOracle.unsafe.putObject(glade, MobAiOracle.unsafe.objectFieldOffset(field), random);
        glade.current = bee; glade.quiet = false;
      } catch (ReflectiveOperationException e) { throw new RuntimeException(e); }
    }
  }

  static class Glade extends MobAiOracle.Probe {
    List<Prep> preps; List<Sky> skies; List<Change> changes; List<Home> homes;
    Map<BlockPos, Hive> hives; Map<Integer, int[]> waits; Mob first; int tick; boolean raining, quiet;

    void sky(boolean raining, boolean stay) {
      this.raining = raining;
      env = EnvironmentAttributeSystem.builder().addConstantLayer(EnvironmentAttributes.BEES_STAY_IN_HIVE, v -> stay).build();
    }

    void prepare(Mob m, int index) {
      try {
        if (first == null) {
          first = m; hives.clear(); AllayOracle.connect(this);
          poi = VillageOracle.poiManager(this);
          for (var b : blocks.entrySet())
            net.minecraft.world.entity.ai.village.poi.PoiTypes.forState(b.getValue()).ifPresent(t -> poi.add(b.getKey(), t));
          for (var h : homes) for (int i = 0; i < h.bees; i++) ((Hive)getBlockEntity(h.at)).storeBee(BeehiveBlockEntity.Occupant.create(0));
          happen(0);
        }
        if (!(m instanceof Bee b)) return;
        // What it drew from its constructor's unseeded random.
        int flower = 25 + 7 * index, validateHive = 22 + index, validateFlower = 33 + index;
        waits.put(index, new int[]{flower, validateHive, validateFlower});
        set(b, "remainingCooldownBeforeLocatingNewFlower", flower);
        for (var w : ((GoalSelector)MobAiOracle.field(Mob.class, "goalSelector").get(b)).getAvailableGoals()) {
          var goal = w.getGoal(); var name = goal.getClass().getSimpleName();
          if (name.equals("ValidateHiveGoal")) wait(goal, "VALIDATE_HIVE_COOLDOWN", validateHive);
          if (name.equals("ValidateFlowerGoal")) wait(goal, "validateFlowerCooldown", validateFlower);
        }
        for (var p : preps) if (p.index == index) p.set.accept(b);
      } catch (Exception e) { throw new RuntimeException(e); }
    }

    static void wait(Object goal, String field, int ticks) throws Exception {
      var unsafe = MobAiOracle.unsafe;
      unsafe.putInt(goal, unsafe.objectFieldOffset(goal.getClass().getDeclaredField(field)), ticks);
    }

    void happen(int t) {
      for (var s : skies) if (s.tick == t) sky(s.raining, s.stay);
      for (var c : changes) if (c.tick == t) {
        var was = current; current = null; setBlock(c.at, c.state, 3, 512); current = was;
      }
    }

    void record(Mob m, JsonObject row) { if (m == first) happen(++tick); }

    Player hitter(Player found, Player listed) { return listed; }
    public boolean isRaining() { return raining; }
    /** A block set to what it is changes nothing (a vine grown twice). */
    public boolean setBlock(BlockPos p, BlockState s, int flags, int recursion) {
      return getBlockState(p) != s && super.setBlock(p, s, flags, recursion);
    }
    public void blockEntityChanged(BlockPos p) {}
    public void updateNeighbourForOutputSignal(BlockPos p, Block b) {}

    public void playSeededSound(Entity e, double x, double y, double z, net.minecraft.core.Holder<net.minecraft.sounds.SoundEvent> s,
        net.minecraft.sounds.SoundSource c, float v, float p, long seed) {
      if (!quiet) super.playSeededSound(e, x, y, z, s, c, v, p, seed);
    }

    public net.minecraft.world.level.block.entity.BlockEntity getBlockEntity(BlockPos p) {
      var s = getBlockState(p);
      if (!(s.getBlock() instanceof BeehiveBlock)) return super.getBlockEntity(p);
      return hives.computeIfAbsent(p.immutable(), at -> new Hive(this, at, s));
    }

    void scene(JsonObject out) {
      var hs = new JsonArray();
      for (var h : homes) { var a = new JsonArray(); a.add(MobAiOracle.at(h.at)); a.add(h.bees); hs.add(a); }
      out.add("hives", hs);
      var ws = new JsonObject();
      waits.forEach((i, w) -> { var a = new JsonArray(); for (int n : w) a.add(n); ws.add(String.valueOf(i), a); });
      out.add("bee_waits", ws);
      var ss = new JsonArray();
      for (var s : skies) { var o = new JsonObject(); o.addProperty("tick", s.tick); o.addProperty("raining", s.raining); o.addProperty("bees_stay", s.stay); ss.add(o); }
      out.add("skies", ss);
      var cs = new JsonArray();
      for (var c : changes) { var o = new JsonObject(); o.addProperty("tick", c.tick); o.add("at", MobAiOracle.at(c.at)); o.addProperty("state", Block.getId(c.state)); cs.add(o); }
      out.add("changes", cs);
      env = EnvironmentAttributeSystem.builder().build(); raining = false; poi = null;
    }
  }

  static final List<MobAiOracle.Hit> UNHIT = List.of();
  static final List<Sky> CLEAR = List.of(new Sky(0, false, false));

  static JsonObject run(Glade level, String name, List<Prep> preps, List<Home> homes, List<Sky> skies, List<Change> changes, List<MobAiOracle.Block> blocks,
      List<MobAiOracle.Spawn> spawns, List<MobAiOracle.Stand> stands, List<MobAiOracle.Hit> hits, int ticks) throws Exception {
    level.preps = preps; level.homes = homes; level.skies = skies; level.changes = changes; level.first = null; level.tick = 0;
    level.hives = new HashMap<>(); level.waits = new TreeMap<>(); level.quiet = false;
    return MobAiOracle.run(level, name, blocks, spawns, stands, hits, ticks);
  }

  static MobAiOracle.Spawn bee(double x, double y, double z, long seed) { return spawn("minecraft:bee", x, y, z, seed, Map.of()); }
  static MobAiOracle.Spawn spawn(String type, double x, double y, double z, long seed, Map<String, Object> data) {
    return new MobAiOracle.Spawn(type, new Vec3(x, y, z), 0, seed, data);
  }
  static MobAiOracle.Stand stand(double x, double y, double z, String mode, String held) { return new MobAiOracle.Stand(new Vec3(x, y, z), mode, held); }
  static List<MobAiOracle.Block> one(int x, int y, int z, BlockState state) { return MobAiOracle.box(x, y, z, x, y, z, state); }

  static void set(Bee b, String field, Object value) {
    try { MobAiOracle.field(Bee.class, field).set(b, value); } catch (Exception e) { throw new RuntimeException(e); }
  }
  static void flag(Bee b, int bit) {
    try {
      var m = Bee.class.getDeclaredMethod("setFlag", int.class, boolean.class); m.setAccessible(true); m.invoke(b, bit, true);
    } catch (Exception e) { throw new RuntimeException(e); }
  }
  static void nectar(Bee b) { flag(b, 8); }
  /** Angry at a mob or player of the scene, as a saved bee is read. */
  static void angry(Bee b, LivingEntity at, long ticks) {
    b.setPersistentAngerEndTime(b.level().getGameTime() + ticks);
    b.setPersistentAngerTarget(EntityReference.of(at));
    b.setTarget(at);
  }

  static JsonObject cases(Glade level) throws Exception {
    var stone = Blocks.STONE.defaultBlockState(); var grass = Blocks.GRASS_BLOCK.defaultBlockState();
    var floor = MobAiOracle.floor(63, 20, grass);
    var wide = MobAiOracle.floor(63, 30, grass);
    var cases = new JsonArray();
    var none = List.<Prep>of(); var empty = List.<Home>of(); var same = List.<Change>of(); var alone = List.<MobAiOracle.Stand>of();
    var nest = Blocks.BEE_NEST.defaultBlockState().setValue(BeehiveBlock.FACING, net.minecraft.core.Direction.SOUTH);
    var box = Blocks.BEEHIVE.defaultBlockState();
    var poppy = Blocks.POPPY.defaultBlockState();
    // About, with nothing to do; around its hive, and back when it is far.
    cases.add(run(level, "bee_wander", none, empty, CLEAR, same, floor, List.of(bee(.5, 64, .5, 901L)), List.of(stand(4.5, 64, 4.5, "survival", null)), UNHIT, 700));
    var far = new BlockPos(-27, 66, -4);
    var meadow = MobAiOracle.scene(wide, one(-27, 66, -4, nest));
    cases.add(run(level, "bee_wander_back", List.of(new Prep(0, b -> b.setHivePos(far))), empty, CLEAR, same, meadow, List.of(bee(8.5, 65, 6.5, 907L)), alone, UNHIT, 600));
    // A flower: it hovers over it, gets its nectar and brings that home.
    var home = new BlockPos(6, 66, 5);
    var garden = MobAiOracle.scene(floor, one(6, 65, 5, stone), one(6, 66, 5, nest), one(2, 64, 1, poppy), one(-3, 64, -2, poppy));
    cases.add(run(level, "bee_pollinate", List.of(new Prep(0, b -> b.setHivePos(home))), empty, CLEAR, same, garden, List.of(bee(.5, 65, .5, 911L)), alone, UNHIT, 1500));
    // One a few blocks off takes it too long: it gives up on it.
    cases.add(run(level, "bee_slow", none, empty, CLEAR, same, MobAiOracle.scene(floor, one(-3, 64, -2, poppy)), List.of(bee(.5, 65, .5, 913L)), alone, UNHIT, 900));
    // Its flower is picked, rain comes, or something hits it as it hovers.
    cases.add(run(level, "bee_flower_gone", none, empty, CLEAR, List.of(new Change(180, new BlockPos(2, 64, 1), Blocks.AIR.defaultBlockState())), garden,
      List.of(bee(.5, 65, .5, 919L)), alone, UNHIT, 500));
    cases.add(run(level, "bee_rain", none, empty, List.of(new Sky(0, false, false), new Sky(200, true, true), new Sky(600, false, false)), same, garden,
      List.of(bee(.5, 65, .5, 929L)), alone, UNHIT, 900));
    cases.add(run(level, "bee_struck", none, empty, CLEAR, same, garden, List.of(bee(.5, 65, .5, 937L)), List.of(stand(3.5, 64, -3.5, "survival", null)),
      List.of(new MobAiOracle.Hit(220, 0, 0, 3.0F)), 700));
    // Flowers of every kind it may not use, and one behind glass it cannot reach.
    var sunflower = Blocks.SUNFLOWER.defaultBlockState();
    var shy = MobAiOracle.scene(floor, one(3, 64, 0, sunflower), one(3, 65, 0, sunflower.setValue(DoublePlantBlock.HALF, DoubleBlockHalf.UPPER)),
      one(0, 64, 3, Blocks.MANGROVE_PROPAGULE.defaultBlockState().setValue(BlockStateProperties.WATERLOGGED, true)));
    cases.add(run(level, "bee_sunflower", none, empty, CLEAR, same, shy, List.of(bee(.5, 65, .5, 941L)), alone, UNHIT, 700));
    var glass = Blocks.GLASS.defaultBlockState();
    var locked = MobAiOracle.scene(floor, MobAiOracle.box(2, 64, -1, 4, 65, 1, glass), one(3, 64, 0, poppy));
    cases.add(run(level, "bee_unreachable", none, empty, CLEAR, same, locked, List.of(bee(.5, 65, .5, 947L)), alone, UNHIT, 900));
    // Back to the flower it knows, from afar; one too far is forgotten.
    var known = MobAiOracle.scene(wide, one(-20, 64, -14, poppy));
    cases.add(run(level, "bee_known_flower", List.of(new Prep(0, b -> { b.setSavedFlowerPos(new BlockPos(-20, 64, -14)); set(b, "ticksWithoutNectarSinceExitingHive", 590); })),
      empty, CLEAR, same, known, List.of(bee(10.5, 66, 9.5, 953L)), alone, UNHIT, 800));
    cases.add(run(level, "bee_far_flower", List.of(new Prep(0, b -> { b.setSavedFlowerPos(new BlockPos(-60, 64, -14)); set(b, "ticksWithoutNectarSinceExitingHive", 590); })),
      empty, CLEAR, same, known, List.of(bee(10.5, 66, 9.5, 967L)), alone, UNHIT, 100));
    // Home with nectar, growing what it flies over.
    var field = new ArrayList<MobAiOracle.Block>(wide);
    var crops = List.of(Blocks.WHEAT.defaultBlockState(), Blocks.CARROTS.defaultBlockState().setValue(CropBlock.AGE, 7), Blocks.MELON_STEM.defaultBlockState(),
      Blocks.SWEET_BERRY_BUSH.defaultBlockState(), Blocks.BEETROOTS.defaultBlockState(), Blocks.TORCHFLOWER_CROP.defaultBlockState(),
      Blocks.CAVE_VINES.defaultBlockState(), Blocks.PITCHER_CROP.defaultBlockState(), Blocks.PUMPKIN_STEM.defaultBlockState());
    for (int x = -20; x <= 20; x++) for (int z = -20; z <= 20; z++)
      field.add(new MobAiOracle.Block(x, 64, z, crops.get(Math.floorMod(x * 7 + z * 3, crops.size()))));
    var farm = MobAiOracle.scene(field, one(-24, 67, -22, box));
    var barn = new BlockPos(-24, 67, -22);
    var shut = MobAiOracle.scene(farm, MobAiOracle.box(-31, 62, -31, 31, 77, -31, glass), MobAiOracle.box(-31, 62, 31, 31, 77, 31, glass),
      MobAiOracle.box(-31, 62, -31, -31, 77, 31, glass), MobAiOracle.box(31, 62, -31, 31, 77, 31, glass), MobAiOracle.box(-31, 78, -31, 31, 78, 31, glass));
    cases.add(run(level, "bee_crops", List.of(new Prep(0, b -> { b.setHivePos(barn); nectar(b); })), empty, CLEAR, same, farm, List.of(bee(6.5, 65, 7.5, 971L)), alone, UNHIT, 900));
    cases.add(run(level, "bee_crops_stay", List.of(new Prep(0, b -> { b.setHivePos(barn); nectar(b); b.setStayOutOfHiveCountdown(1400); })), empty, CLEAR, same, shut,
      List.of(bee(-10.5, 65, -9.5, 977L)), alone, UNHIT, 1500));
    // A hive that is full is dropped at its door, and another looked for; two bees meet at the last place.
    var second = new BlockPos(-6, 65, -8);
    var yard = MobAiOracle.scene(floor, one(6, 65, 5, stone), one(6, 66, 5, nest), one(-6, 64, -8, stone), one(-6, 65, -8, box));
    cases.add(run(level, "bee_full_hive", List.of(new Prep(0, b -> { b.setHivePos(home); nectar(b); })), List.of(new Home(home, 3), new Home(second, 1)), CLEAR, same, yard,
      List.of(bee(.5, 65, .5, 983L)), alone, UNHIT, 700));
    cases.add(run(level, "bee_last_place", List.of(new Prep(0, b -> { b.setHivePos(home); nectar(b); }), new Prep(1, b -> { b.setHivePos(home); nectar(b); }),
      new Prep(2, b -> { b.setHivePos(home); nectar(b); })), List.of(new Home(home, 2)), CLEAR, same, yard,
      List.of(bee(1.5, 65, 4.5, 991L), bee(2.5, 66, 6.5, 997L), bee(-1.5, 65, 2.5, 1009L)), alone, UNHIT, 400));
    // At night it looks for a hive; one near fire is no home; one walled in is given up on.
    cases.add(run(level, "bee_night", none, empty, List.of(new Sky(0, false, true)), same, yard, List.of(bee(.5, 65, .5, 1013L)), alone, UNHIT, 400));
    var burning = MobAiOracle.scene(yard, one(6, 65, 6, Blocks.NETHERRACK.defaultBlockState()), one(6, 66, 6, Blocks.FIRE.defaultBlockState()));
    cases.add(run(level, "bee_fire", List.of(new Prep(0, b -> { b.setHivePos(home); nectar(b); })), empty, CLEAR,
      List.of(new Change(300, new BlockPos(6, 66, 6), Blocks.AIR.defaultBlockState())), burning, List.of(bee(.5, 65, .5, 1019L)), alone, UNHIT, 600));
    var walled = MobAiOracle.scene(floor, MobAiOracle.box(5, 64, 4, 9, 68, 8, stone), one(7, 66, 6, nest));
    cases.add(run(level, "bee_walled_hive", List.of(new Prep(0, b -> { b.setHivePos(new BlockPos(7, 66, 6)); nectar(b); })), empty, CLEAR, same, walled,
      List.of(bee(.5, 65, .5, 1021L)), alone, UNHIT, 700));
    // Its hive is broken as it is on its way.
    cases.add(run(level, "bee_hive_gone", List.of(new Prep(0, b -> { b.setHivePos(barn); nectar(b); })), empty, CLEAR,
      List.of(new Change(60, barn, Blocks.AIR.defaultBlockState())), farm, List.of(bee(9.5, 66, 8.5, 1031L)), alone, UNHIT, 400));
    // Hit, it and the bees around it turn on the player; each stings once and dies of it.
    var swarm = List.of(bee(.5, 64, .5, 1033L), bee(3.5, 65, 2.5, 1039L), bee(-2.5, 66, -3.5, 1049L));
    var hall = MobAiOracle.scene(floor, MobAiOracle.box(-20, 64, -20, 20, 75, -20, glass), MobAiOracle.box(-20, 64, 20, 20, 75, 20, glass),
      MobAiOracle.box(-20, 64, -20, -20, 75, 20, glass), MobAiOracle.box(20, 64, -20, 20, 75, 20, glass), MobAiOracle.box(-20, 76, -20, 20, 76, 20, glass));
    cases.add(run(level, "bee_anger", none, empty, CLEAR, same, hall, swarm, List.of(stand(6.5, 64, -4.5, "survival", null)), List.of(new MobAiOracle.Hit(20, 0, 0, 1.0F)), 1500));
    cases.add(run(level, "bee_shield", none, empty, CLEAR, same, floor, List.of(bee(.5, 64, .5, 1051L)), List.of(stand(5.5, 64, 3.5, "survival:shield", null)),
      List.of(new MobAiOracle.Hit(20, 0, 0, 1.0F)), 300));
    cases.add(run(level, "bee_creative", none, empty, CLEAR, same, floor, List.of(bee(.5, 64, .5, 1061L), bee(3.5, 64, .5, 1063L)), List.of(stand(5.5, 64, 3.5, "creative", null)),
      List.of(new MobAiOracle.Hit(20, 0, 0, 1.0F)), 300));
    // Out of its reach: it calms down.
    cases.add(run(level, "bee_calms", List.of(new Prep(0, b -> angry(b, b.level().players().get(0), 200))), empty, CLEAR, same,
      MobAiOracle.scene(floor, MobAiOracle.box(7, 64, 7, 9, 67, 9, glass), MobAiOracle.box(8, 64, 8, 8, 65, 8, Blocks.AIR.defaultBlockState())),
      List.of(bee(.5, 64, .5, 1069L)), List.of(stand(8.5, 64, 8.5, "survival", null)), UNHIT, 500));
    // It stings a mob it was angry at.
    cases.add(run(level, "bee_stings_mob", List.of(new Prep(1, b -> angry(b, (LivingEntity)((Glade)b.level()).first, 600))), empty, CLEAR, same, floor,
      List.of(spawn("minecraft:pig", 5.5, 64, 4.5, 1087L, Map.of("no_ai", true)), bee(.5, 65, .5, 1091L)), alone, UNHIT, 400));
    // One that stung long ago dies soon (kept in by glass).
    var jar = MobAiOracle.scene(floor, MobAiOracle.box(-8, 64, -8, 8, 72, 8, glass), MobAiOracle.box(-7, 64, -7, 7, 71, 7, Blocks.AIR.defaultBlockState()));
    cases.add(run(level, "bee_dies", List.of(new Prep(0, b -> { flag(b, 4); })), empty, CLEAR, same, jar, List.of(bee(.5, 65, .5, 1093L)), alone, UNHIT, 1300));
    // Under water it drowns; it swims up if it can.
    var lake = MobAiOracle.scene(MobAiOracle.floor(59, 14, stone), MobAiOracle.box(-14, 60, -14, 14, 62, 14, Blocks.WATER.defaultBlockState()));
    cases.add(run(level, "bee_water", none, empty, CLEAR, same, lake, List.of(bee(.5, 60, .5, 1097L)), alone, UNHIT, 300));
    // After a flower in a hand, and a young one after a grown one.
    cases.add(run(level, "bee_tempt", none, empty, CLEAR, same, floor, List.of(bee(.5, 64, .5, 1103L)), List.of(stand(6.5, 64, 5.5, "survival", "minecraft:dandelion")), UNHIT, 300));
    cases.add(run(level, "bee_young", none, empty, CLEAR, same, floor, List.of(bee(8.5, 65, 6.5, 1109L), spawn("minecraft:bee", -4.5, 64, -3.5, 1117L, Map.of("baby", true))), alone, UNHIT, 500));
    var out = new JsonObject(); out.addProperty("version", "26.3");
    out.addProperty("server_sha1", "33680f5f2ac32864d6d7cf5e56a705fdb3e05f4c"); out.add("cases", cases);
    return out;
  }

  public static void main(String[] args) throws Exception {
    if (!args[0].equals("cases")) throw new IllegalArgumentException("usage: BeeOracle cases OUT.json");
    var level = MobAiOracle.setup(Glade.class);
    // A fluid keeps the shape of the first place it was asked at, so what
    // later rays meet depends on it; here each place gets its own.
    for (var fluid : List.of(net.minecraft.world.level.material.Fluids.WATER, net.minecraft.world.level.material.Fluids.FLOWING_WATER))
      MobAiOracle.setFinal(net.minecraft.world.level.material.FlowingFluid.class, "shapes", fluid, new IdentityHashMap<Object, Object>() {
        public Object computeIfAbsent(Object k, java.util.function.Function<? super Object, ?> f) { return f.apply(k); }
      });
    var out = cases(level);
    var text = new GsonBuilder().disableHtmlEscaping().serializeNulls().create().toJson(out);
    Files.writeString(java.nio.file.Path.of(args[1]), text);
    // What each scene shows, and what they must show between them.
    var seen = new TreeSet<String>();
    for (var c : out.getAsJsonArray("cases")) {
      var o = c.getAsJsonObject(); var here = new TreeMap<String, Integer>();
      for (var t : o.getAsJsonArray("ticks")) for (var r : t.getAsJsonArray()) {
        var row = r.getAsJsonObject();
        for (var g : row.get("goals").getAsString().split(",")) if (!g.isEmpty()) here.merge(g.replaceAll("^\\d+:", ""), 1, Integer::sum);
        for (var s : row.getAsJsonArray("sounds")) {
          var e = s.getAsJsonObject();
          for (var k : List.of("enter_hive", "block")) if (e.has(k)) here.merge(k, 1, Integer::sum);
          if (e.has("sound")) here.merge(e.get("sound").getAsString(), 1, Integer::sum);
        }
        if (!row.getAsJsonArray("hits").isEmpty()) here.merge("hit", 1, Integer::sum);
        var d = row.getAsJsonObject("data");
        if (d.has("nectar")) for (var k : List.of("nectar", "stung", "rolling")) if (d.get(k).getAsBoolean()) here.merge(k, 1, Integer::sum);
        if (d.has("given_up") && !d.getAsJsonArray("given_up").isEmpty()) here.merge("given_up", 1, Integer::sum);
      }
      seen.addAll(here.keySet());
      System.out.println(o.get("name").getAsString() + ": " + here);
    }
    for (var needed : List.of("enter_hive", "block", "hit", "nectar", "stung", "rolling", "given_up", "minecraft:entity.bee.sting",
        "minecraft:entity.bee.pollinate", "minecraft:entity.bee.hurt", "minecraft:entity.bee.death"))
      if (!seen.contains(needed)) throw new AssertionError("no scene shows " + needed);
    System.out.println("PASS: " + out.getAsJsonArray("cases").size() + " vanilla traces of bees");
  }
}
