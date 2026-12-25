import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.BlockPos;
import net.minecraft.core.Direction;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.animal.Animal;
import net.minecraft.world.entity.ai.memory.MemoryModuleType;
import net.minecraft.world.entity.animal.armadillo.Armadillo;
import net.minecraft.world.entity.animal.frog.Frog;
import net.minecraft.world.entity.animal.frog.Tadpole;
import net.minecraft.world.entity.animal.goat.Goat;
import net.minecraft.world.item.ItemStack;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.phys.Vec3;

/**
 * Animals with brains (VMC-043k) ticking whole, in MobAiOracle's probe level
 * and trace format (`MobAiOracle.run`): armadillos rolling up from what
 * scares them, peeking, unrolling, panicking, following food and parents,
 * breeding and shedding scutes; goats leaping over ledges, ramming players,
 * mobs and logs, and what they do between; frogs croaking, leaping to lily
 * pads, swimming, eating slimes and laying spawn; tadpoles swimming, flopping
 * and growing up; copper golems strolling, ageing, turning to stone and
 * carrying items from chest to chest.
 * `cases OUT` writes the traces `check_mob_ai.exs` replays.
 */
public class BrainAnimalOracle {
  /**
   * What a scene sets on mob `index`: burning ticks, in love, ticks to its next
   * scute (0: as drawn); a goat's cooldowns before its next long jump and ram
   * (0: none) and whether it screams; whether a frog is pregnant.
   */
  record Prep(int index, int fire, boolean love, int scute, int jump, int ram, boolean screams, boolean pregnant) {
    Prep(int index, int fire, boolean love, int scute, int jump, int ram, boolean screams) { this(index, fire, love, scute, jump, ram, screams, false); }
    Prep(int index, int fire, boolean love, int scute) { this(index, fire, love, scute, 0, 0, false); }
    static Prep goat(int index, int jump, int ram) { return new Prep(index, 0, false, 0, jump, ram, false); }
    static Prep frog(int index, int jump) { return new Prep(index, 0, false, 0, jump, 0, false); }
  }

  /**
   * `Collections.shuffle`'s random (a long jump's angles), which nothing
   * seeds: a copy of the level's as each shuffle of the four begins, which is
   * how ValiMC orders them.
   */
  static class Shuffles extends Random {
    static final int ANGLES = 4;
    final Pasture level; net.minecraft.util.RandomSource copy;
    Shuffles(Pasture level) { this.level = level; }
    public int nextInt(int bound) {
      try {
        if (bound == ANGLES) {
          var seed = MobAiOracle.field(net.minecraft.world.level.levelgen.LegacyRandomSource.class, "seed");
          copy = net.minecraft.util.RandomSource.create(0);
          ((java.util.concurrent.atomic.AtomicLong)seed.get(copy)).set(((java.util.concurrent.atomic.AtomicLong)seed.get(level.getRandom())).get());
        }
      } catch (Exception e) { throw new RuntimeException(e); }
      return copy.nextInt(bound);
    }
  }

  static class Pasture extends MobAiOracle.Probe {
    List<Prep> preps;
    void prepare(Mob m, int index) {
      // As the check names it: a goat's horn follows from its uuid.
      m.setUUID(new UUID(m.getId(), 0));
      for (var p : preps) if (p.index == index) try {
        if (p.fire > 0) m.setRemainingFireTicks(p.fire);
        if (p.love) ((Animal)m).setInLoveTime(600);
        if (p.scute > 0) MobAiOracle.field(Armadillo.class, "scuteTime").setInt(m, p.scute);
        if (p.jump > 0) m.getBrain().setMemory(MemoryModuleType.LONG_JUMP_COOLDOWN_TICKS, p.jump);
        if (p.ram > 0) m.getBrain().setMemory(MemoryModuleType.RAM_COOLDOWN_TICKS, p.ram);
        if (p.pregnant) m.getBrain().setMemory(MemoryModuleType.IS_PREGNANT, net.minecraft.util.Unit.INSTANCE);
        if (p.screams) ((Goat)m).setScreamingGoat(true);
      } catch (Exception e) { throw new RuntimeException(e); }
    }
    void scene(JsonObject out) {
      var ps = new JsonArray();
      for (var p : preps) if (p.fire > 0) {
        var o = new JsonObject(); o.addProperty("index", p.index); o.add("equipment", new JsonObject());
        o.addProperty("baby", false); o.addProperty("loot", false); o.addProperty("fire", p.fire); o.add("flags", new JsonArray());
        ps.add(o);
      }
      out.add("prepare", ps);
      out.add("chests", stockAtStart);
    }
    // The chests copper golems carry between (VMC-043m3). Their lids' sounds,
    // pitched by the level's random, are the owner's.
    static final Map<BlockPos, net.minecraft.world.level.block.entity.BlockEntity> stocks = new LinkedHashMap<>();
    static JsonElement stockAtStart = JsonNull.INSTANCE;
    static boolean quiet;
    Map<BlockPos, net.minecraft.world.level.block.entity.BlockEntity> stocks() { return stocks; }
    JsonElement stock() {
      if (stocks.isEmpty()) return JsonNull.INSTANCE;
      var out = new JsonArray();
      for (var e : stocks.entrySet()) {
        var o = new JsonObject(); o.add("at", MobAiOracle.cell(e.getKey())); var slots = new JsonArray();
        var chest = (net.minecraft.world.Container)e.getValue();
        for (int i = 0; i < chest.getContainerSize(); i++) if (!chest.getItem(i).isEmpty()) {
          var s = new JsonArray(); s.add(i); s.add(chest.getItem(i).getItem().toString()); s.add(chest.getItem(i).getCount()); slots.add(s);
        }
        o.add("slots", slots); out.add(o);
      }
      return out;
    }
    void put(Stock stock, net.minecraft.world.level.block.state.BlockState state) {
      var chest = new net.minecraft.world.level.block.entity.ChestBlockEntity(state.is(Blocks.TRAPPED_CHEST)
          ? net.minecraft.world.level.block.entity.BlockEntityTypes.TRAPPED_CHEST : net.minecraft.world.level.block.entity.BlockEntityTypes.CHEST, stock.at, state) {
        public void startOpen(net.minecraft.world.entity.ContainerUser u) { quiet = true; super.startOpen(u); quiet = false; }
        public void stopOpen(net.minecraft.world.entity.ContainerUser u) { quiet = true; super.stopOpen(u); quiet = false; }
      };
      for (var s : stock.slots) chest.setItem((Integer)s[0], new ItemStack((net.minecraft.world.item.Item)s[1], (Integer)s[2]));
      chest.setLevel(this);
      stocks.put(stock.at, chest);
    }
    static final net.minecraft.util.RandomSource still = net.minecraft.util.RandomSource.create(1L);
    public net.minecraft.util.RandomSource getRandom() { return quiet ? still : super.getRandom(); }
    public void playSeededSound(Entity e, double x, double y, double z, net.minecraft.core.Holder<net.minecraft.sounds.SoundEvent> s,
        net.minecraft.sounds.SoundSource c, float v, float p, long seed) { if (!quiet) super.playSeededSound(e, x, y, z, s, c, v, p, seed); }
    public void blockEvent(BlockPos p, net.minecraft.world.level.block.Block b, int b0, int b1) { if (!quiet) super.blockEvent(p, b, b0, b1); }
    public void scheduleTick(BlockPos p, net.minecraft.world.level.block.Block b, int delay) { if (!quiet) super.scheduleTick(p, b, delay); }
    // Peeks and hearts are its own row's.
    public void broadcastEntityEvent(Entity e, byte b) {
      if (!(e instanceof Mob m) || !MobAiOracle.brainAnimal(m)) { super.broadcastEntityEvent(e, b); return; }
      var o = new JsonObject(); o.addProperty("entity_event", (int)b);
      sounds.computeIfAbsent(e, k -> new ArrayList<>()).add(o);
    }
    // A door's other half follows it, as `DoorBlock.updateShape` has it
    // through the shape updates the probe does not run: open or shut with
    // it, and destroyed (with drops) when it is gone.
    public boolean setBlock(BlockPos p, net.minecraft.world.level.block.state.BlockState state, int flags, int recursion) {
      var old = getBlockState(p);
      super.setBlock(p, state, flags, recursion);
      if (!(old.getBlock() instanceof net.minecraft.world.level.block.DoorBlock) || (flags & 16) != 0 || recursion <= 0) return true;
      var half = net.minecraft.world.level.block.DoorBlock.HALF;
      var other = old.getValue(half) == net.minecraft.world.level.block.state.properties.DoubleBlockHalf.LOWER ? p.above() : p.below();
      var o = getBlockState(other);
      if (!o.is(old.getBlock()) || o.getValue(half) == old.getValue(half)) return true;
      if (state.is(old.getBlock())) {
        var open = net.minecraft.world.level.block.DoorBlock.OPEN;
        if (o.getValue(open) != state.getValue(open)) super.setBlock(other, o.setValue(open, state.getValue(open)), flags & -34, recursion - 1);
      } else destroyBlock(other, true, null, recursion - 1);
      return true;
    }
    // The statue a copper golem turns into takes its name.
    public net.minecraft.world.level.block.entity.BlockEntity getBlockEntity(BlockPos p) {
      if (stocks.containsKey(p)) return stocks.get(p);
      var s = getBlockState(p);
      return s.getBlock() instanceof net.minecraft.world.level.block.CopperGolemStatueBlock
          ? new net.minecraft.world.level.block.entity.CopperGolemStatueBlockEntity(p, s) : super.getBlockEntity(p);
    }
    // A child and its orbs are AnimalOracle's to compare.
    public boolean addFreshEntity(Entity e) {
      // What a goat's child has of its own: its voice and first cooldowns.
      if (e instanceof Goat g) try {
        var o = new JsonObject(); o.addProperty("add", "minecraft:goat"); o.add("position", MobAiOracle.bits(e.position()));
        var d = MobAiOracle.data(g); var child = new JsonArray();
        for (var key : List.of("age", "screaming", "jump_cooldown", "ram_cooldown")) child.add(d.get(key));
        o.add("child", child); sounds.computeIfAbsent(current, k -> new ArrayList<>()).add(o);
        return true;
      } catch (Exception x) { throw new RuntimeException(x); }
      if (e instanceof Animal && !(current instanceof Tadpole) || e instanceof ExperienceOrb) return true;
      // Nor what a frog's meal leaves (LootOracle's).
      if (current instanceof Frog && e instanceof net.minecraft.world.entity.item.ItemEntity) return true;
      return super.addFreshEntity(e);
    }
  }

  /** A chest and its stacks: slot, item, count each. */
  record Stock(BlockPos at, List<Object[]> slots) {
    static Stock of(int x, int y, int z, Object... slots) {
      var out = new ArrayList<Object[]>();
      for (int i = 0; i < slots.length; i += 3) out.add(new Object[]{slots[i], slots[i + 1], slots[i + 2]});
      return new Stock(new BlockPos(x, y, z), out);
    }
  }

  static JsonObject run(Pasture level, String name, List<Prep> preps, List<MobAiOracle.Block> blocks, List<MobAiOracle.Spawn> spawns,
      List<MobAiOracle.Stand> stands, List<MobAiOracle.Hit> hits, int ticks) throws Exception {
    return run(level, name, List.of(), preps, blocks, spawns, stands, hits, ticks);
  }

  static JsonObject run(Pasture level, String name, List<Stock> stocks, List<Prep> preps, List<MobAiOracle.Block> blocks,
      List<MobAiOracle.Spawn> spawns, List<MobAiOracle.Stand> stands, List<MobAiOracle.Hit> hits, int ticks) throws Exception {
    level.preps = preps;
    level.stocks.clear();
    for (var s : stocks) for (var b : blocks) if (new BlockPos(b.x(), b.y(), b.z()).equals(s.at)) level.put(s, b.state());
    level.stockAtStart = level.stock();
    return MobAiOracle.run(level, name, blocks, spawns, stands, hits, ticks);
  }

  static MobAiOracle.Spawn armadillo(double x, double z, long seed) { return armadillo(x, z, seed, Map.of()); }
  static MobAiOracle.Spawn armadillo(double x, double z, long seed, Map<String, Object> data) {
    return new MobAiOracle.Spawn("minecraft:armadillo", new Vec3(x, 64, z), 0, seed, data);
  }

  static MobAiOracle.Spawn goat(double x, double y, double z, long seed) { return goat(x, y, z, seed, Map.of()); }
  static MobAiOracle.Spawn goat(double x, double y, double z, long seed, Map<String, Object> data) {
    return new MobAiOracle.Spawn("minecraft:goat", new Vec3(x, y, z), 0, seed, data);
  }

  static void goats(Pasture level, JsonArray cases) throws Exception {
    var stone = Blocks.STONE.defaultBlockState();
    var floor = MobAiOracle.floor(63, 12, Blocks.GRASS_BLOCK.defaultBlockState());
    var baby = Map.<String, Object>of("baby", true);
    var still = Map.<String, Object>of("no_ai", true);
    int never = 100000;
    // Between its jumps and rams it wanders, looks about and stays near.
    cases.add(run(level, "goat_idle", List.of(Prep.goat(0, never, never)), floor, List.of(goat(.5, 64, .5, 401L)),
      List.of(new MobAiOracle.Stand(new Vec3(5.5, 64, 3.5), "creative", null)), List.of(), 500));
    // It leaps between ledges it cannot walk to.
    var ledges = new ArrayList<>(MobAiOracle.box(-1, 63, -1, 1, 63, 1, stone));
    ledges.addAll(MobAiOracle.box(4, 64, -1, 5, 64, 1, stone));
    ledges.addAll(MobAiOracle.box(-5, 62, -2, -4, 62, 0, stone));
    ledges.addAll(MobAiOracle.box(-1, 66, 4, 1, 66, 5, stone));
    ledges.addAll(MobAiOracle.box(0, 61, -5, 1, 61, -4, stone));
    for (long seed : new long[]{409L, 419L, 421L})
      cases.add(run(level, "goat_ledges_" + seed, List.of(new Prep(0, 0, false, 0, 30, never, seed == 419L)), ledges, List.of(goat(.5, 64, .5, seed)),
        List.of(), List.of(), 500));
    // The same on open ground, a baby and a screaming goat among them.
    cases.add(run(level, "goat_leaps", List.of(Prep.goat(0, 10, never), new Prep(1, 0, false, 0, 20, never, true), Prep.goat(2, 25, never)),
      floor, List.of(goat(.5, 64, .5, 431L), goat(-6.5, 64, 4.5, 433L), goat(5.5, 64, -5.5, 439L, baby)), List.of(), List.of(), 400));
    // It backs off and rams a player who stands still, as a baby and a screaming goat do.
    var player = List.of(new MobAiOracle.Stand(new Vec3(.5, 64, .5), "survival", null));
    cases.add(run(level, "goat_ram", List.of(Prep.goat(0, never, 10)), floor, List.of(goat(4.5, 64, 2.5, 443L)), player, List.of(), 400));
    cases.add(run(level, "goat_ram_baby", List.of(Prep.goat(0, never, 10)), floor, List.of(goat(-3.5, 64, 2.5, 449L, baby)), player, List.of(), 400));
    cases.add(run(level, "goat_ram_screams", List.of(new Prep(0, 0, false, 0, never, 10, true)), floor, List.of(goat(2.5, 64, -4.5, 457L)),
      player, List.of(), 700));
    // A cow is pushed the same way (off the floor, in the end), and no goat
    // rams another.
    cases.add(run(level, "goat_ram_cow", List.of(Prep.goat(1, never, 10)), floor,
      List.of(new MobAiOracle.Spawn("minecraft:cow", new Vec3(.5, 64, .5), 0, 467L), goat(5.5, 64, 1.5, 479L)), List.of(), List.of(), 115));
    cases.add(run(level, "goat_ram_goat", List.of(Prep.goat(0, never, 10), Prep.goat(1, never, 15)), floor,
      List.of(goat(.5, 64, .5, 487L), goat(4.5, 64, 1.5, 491L)), List.of(), List.of(), 200));
    // An armour stand is rammed too, unless mobs may not grief; one that is
    // invisible, a marker or invulnerable is not (VMC-097j). (Up to the ram:
    // the scene's stand does not fly off.)
    for (var doll : List.of("", "griefing", "invisible", "marker", "invulnerable")) {
      level.griefing = !doll.equals("griefing");
      level.dolls = List.of(new MobAiOracle.Doll(new Vec3(.5, 64, .5), doll));
      cases.add(run(level, "goat_ram_stand_" + doll, List.of(Prep.goat(0, never, 10)), floor, List.of(goat(5.5, 64, 1.5, 541L)), List.of(), List.of(), doll.isEmpty() ? 61 : 120));
    }
    level.griefing = true; level.dolls = List.of();
    // Its target lies under a log: the charge ends at the log and costs a
    // horn, until a screaming goat has none left.
    var logs = new ArrayList<>(floor);
    logs.addAll(MobAiOracle.box(0, 65, 0, 0, 66, 0, Blocks.OAK_LOG.defaultBlockState()));
    for (long seed : new long[]{499L, 503L})
      cases.add(run(level, "goat_horn_" + seed, List.of(new Prep(1, 0, false, 0, never, 10, seed == 503L)), logs,
        List.of(new MobAiOracle.Spawn("minecraft:silverfish", new Vec3(.5, 64, .5), 0, 507L, still), goat(5.5, 64, .5, seed)),
        List.of(), List.of(), 900));
    // Hit it panics; burning too.
    cases.add(run(level, "goat_hit", List.of(Prep.goat(0, never, never)), floor, List.of(goat(.5, 64, .5, 509L)),
      List.of(new MobAiOracle.Stand(new Vec3(2.5, 64, 1.5), "survival", null)), List.of(new MobAiOracle.Hit(20, 0, 0, 2.0F)), 200));
    cases.add(run(level, "goat_burning", List.of(new Prep(0, 90, false, 0, never, never, true)), floor, List.of(goat(.5, 64, .5, 521L)),
      List.of(), List.of(), 200));
    // Wheat tempts them, and holds back jumps and rams that are due.
    cases.add(run(level, "goat_tempt", List.of(Prep.goat(0, 20, 20), Prep.goat(1, never, never)), floor,
      List.of(goat(.5, 64, .5, 523L), goat(-3.5, 64, 2.5, 541L, baby)),
      List.of(new MobAiOracle.Stand(new Vec3(6.5, 64, -3.5), "survival", "minecraft:wheat")), List.of(), 300));
    cases.add(run(level, "goat_baby", List.of(Prep.goat(0, never, never), Prep.goat(1, never, never)), floor,
      List.of(goat(8.5, 64, .5, 547L), goat(-3.5, 64, 2.5, 557L, baby)), List.of(), List.of(), 300));
    cases.add(run(level, "goat_breed", List.of(new Prep(0, 0, true, 0, never, never, true), new Prep(1, 0, true, 0, never, never, false)), floor,
      List.of(goat(-2.5, 64, .5, 563L), goat(3.5, 64, 2.5, 569L)), List.of(), List.of(), 300));
    // It swims.
    var pool = new ArrayList<>(floor);
    pool.addAll(MobAiOracle.box(-4, 61, -4, 4, 61, 4, stone));
    pool.addAll(MobAiOracle.box(-4, 62, -4, 4, 63, 4, Blocks.WATER.defaultBlockState()));
    cases.add(run(level, "goat_swim", List.of(Prep.goat(0, 40, never)), pool, List.of(goat(.5, 62.5, .5, 571L)), List.of(), List.of(), 300));
  }

  static MobAiOracle.Spawn frog(double x, double y, double z, long seed) {
    return new MobAiOracle.Spawn("minecraft:frog", new Vec3(x, y, z), 0, seed);
  }

  static void frogs(Pasture level, JsonArray cases) throws Exception {
    var stone = Blocks.STONE.defaultBlockState();
    var water = Blocks.WATER.defaultBlockState();
    var floor = MobAiOracle.floor(63, 12, Blocks.GRASS_BLOCK.defaultBlockState());
    var small = Map.<String, Object>of("size", 1);
    int never = 100000;
    // Between its leaps it croaks, wanders and looks at a player.
    for (long seed : new long[]{601L, 607L})
      cases.add(run(level, "frog_idle_" + seed, List.of(Prep.frog(0, never)), floor, List.of(frog(.5, 64, .5, seed)),
        List.of(new MobAiOracle.Stand(new Vec3(4.5, 64, 3.5), "creative", null)), List.of(), 500));
    // It leaps about the open ground, by itself and beside another.
    cases.add(run(level, "frog_leaps", List.of(Prep.frog(0, 10), Prep.frog(1, 25)), floor,
      List.of(frog(.5, 64, .5, 613L), frog(-6.5, 64, 4.5, 617L)), List.of(), List.of(), 500));
    // From a bank to lily pads and a big dripleaf on the water.
    var pond = new ArrayList<>(MobAiOracle.floor(60, 12, stone));
    pond.addAll(MobAiOracle.box(-7, 61, -7, 7, 62, 7, water));
    pond.addAll(MobAiOracle.box(-1, 61, -1, 1, 62, 1, stone));
    for (var at : new int[][]{{3, 0}, {-3, 1}, {0, 3}, {2, -3}, {-3, -3}})
      pond.addAll(MobAiOracle.box(at[0], 63, at[1], at[0], 63, at[1], Blocks.LILY_PAD.defaultBlockState()));
    pond.addAll(MobAiOracle.box(4, 63, 3, 4, 63, 3, Blocks.BIG_DRIPLEAF.defaultBlockState()));
    for (long seed : new long[]{619L, 631L, 641L})
      cases.add(run(level, "frog_pads_" + seed, List.of(Prep.frog(0, 20)), pond, List.of(frog(.5, 63, .5, seed)), List.of(), List.of(), 600));
    // It swims, dives and gets out on the bank.
    var lake = new ArrayList<>(MobAiOracle.floor(57, 12, stone));
    lake.addAll(MobAiOracle.box(-10, 58, -10, 10, 62, 10, water));
    for (long seed : new long[]{643L, 647L})
      cases.add(run(level, "frog_swims_" + seed, List.of(Prep.frog(0, 30)), lake, List.of(frog(.5, 60, .5, seed)), List.of(), List.of(), 400));
    var shore = new ArrayList<>(lake);
    shore.addAll(MobAiOracle.box(5, 58, -10, 10, 62, 10, stone));
    cases.add(run(level, "frog_lands", List.of(Prep.frog(0, never)), shore, List.of(frog(.5, 60, .5, 653L)), List.of(), List.of(), 400));
    // Small slimes and magma cubes are food, a big one is not.
    for (var cube : List.of("minecraft:slime", "minecraft:magma_cube"))
      cases.add(run(level, "frog_eats_" + cube.substring(10), List.of(Prep.frog(1, never)), floor, List.of(
        new MobAiOracle.Spawn(cube, new Vec3(5.5, 64, 2.5), 0, 659L, small), frog(.5, 64, .5, 661L)), List.of(), List.of(), 300));
    cases.add(run(level, "frog_big_slime", List.of(Prep.frog(1, never)), floor, List.of(
      new MobAiOracle.Spawn("minecraft:slime", new Vec3(5.5, 64, 2.5), 0, 673L, Map.of("size", 2)), frog(.5, 64, .5, 677L)),
      List.of(), List.of(), 200));
    // One it sees but cannot reach it gives up on.
    var perch = new ArrayList<>(floor);
    perch.addAll(MobAiOracle.box(4, 64, 0, 4, 68, 0, stone));
    cases.add(run(level, "frog_perch", List.of(Prep.frog(1, never)), perch, List.of(
      new MobAiOracle.Spawn("minecraft:slime", new Vec3(4.05, 69, .5), 0, 683L, Map.of("size", 1, "no_ai", true)), frog(.5, 64, .5, 691L)),
      List.of(), List.of(), 200));
    // Two in love: one is pregnant, and lays its spawn on the water's edge.
    var bank = new ArrayList<>(floor);
    bank.addAll(MobAiOracle.box(3, 62, -4, 8, 62, 4, stone));
    bank.addAll(MobAiOracle.box(4, 63, -3, 7, 63, 3, water));
    cases.add(run(level, "frog_breed", List.of(new Prep(0, 0, true, 0, never, 0, false), new Prep(1, 0, true, 0, never, 0, false)), bank,
      List.of(frog(-2.5, 64, .5, 701L), frog(1.5, 64, 2.5, 709L)), List.of(), List.of(), 600));
    for (long seed : new long[]{719L, 727L})
      cases.add(run(level, "frog_lays_" + seed, List.of(new Prep(0, 0, false, 0, never, 0, false, true)), bank, List.of(frog(-2.5, 64, .5, seed)),
        List.of(), List.of(), 400));
    // A slime ball tempts it, on land and in the water.
    cases.add(run(level, "frog_tempt", List.of(Prep.frog(0, 20)), floor, List.of(frog(.5, 64, .5, 733L)),
      List.of(new MobAiOracle.Stand(new Vec3(6.5, 64, -3.5), "survival", "minecraft:slime_ball")), List.of(), 300));
    cases.add(run(level, "frog_tempt_swims", List.of(Prep.frog(0, 20)), lake, List.of(frog(.5, 61, .5, 739L)),
      List.of(new MobAiOracle.Stand(new Vec3(6.5, 61, -3.5), "survival", "minecraft:slime_ball")), List.of(), 200));
    // Hit it panics, on land and in the water; burning too.
    var player = List.of(new MobAiOracle.Stand(new Vec3(2.5, 64, 1.5), "survival", null));
    cases.add(run(level, "frog_hit", List.of(Prep.frog(0, never)), floor, List.of(frog(.5, 64, .5, 743L)), player,
      List.of(new MobAiOracle.Hit(20, 0, 0, 2.0F)), 200));
    cases.add(run(level, "frog_hit_swims", List.of(Prep.frog(0, never)), lake, List.of(frog(.5, 61, .5, 751L)), player,
      List.of(new MobAiOracle.Hit(20, 0, 0, 2.0F)), 200));
    cases.add(run(level, "frog_burning", List.of(new Prep(0, 90, false, 0, never, 0, false)), bank, List.of(frog(.5, 64, .5, 757L)),
      List.of(), List.of(), 200));
  }

  static MobAiOracle.Spawn tadpole(double x, double y, double z, long seed, Map<String, Object> data) {
    return new MobAiOracle.Spawn("minecraft:tadpole", new Vec3(x, y, z), 0, seed, data);
  }

  /** VMC-043k4: tadpoles, fish with a brain. */
  static void tadpoles(Pasture level, JsonArray cases) throws Exception {
    var grass = Blocks.GRASS_BLOCK.defaultBlockState();
    var floor = MobAiOracle.floor(63, 12, grass);
    var lake = new ArrayList<>(MobAiOracle.floor(56, 12, grass));
    lake.addAll(MobAiOracle.box(-12, 57, -12, 12, 62, 12, Blocks.WATER.defaultBlockState()));
    var young = Map.<String, Object>of();
    var watcher = List.of(new MobAiOracle.Stand(new Vec3(4.5, 63, 3.5), "creative", null));
    // Two about in a lake, one of them near a player.
    for (long seed : new long[]{761L, 769L, 773L})
      cases.add(run(level, "tadpole_swims_" + seed, List.of(), lake, List.of(tadpole(.5, 60, .5, seed, young), tadpole(-6.5, 59, -5.5, seed + 1000, young)),
        seed == 761L ? List.of() : watcher, List.of(), 500));
    // Out of the water it flops about and dries out.
    cases.add(run(level, "tadpole_flops", List.of(), floor, List.of(tadpole(.5, 64, .5, 787L, young)), List.of(), List.of(), 370));
    // A slime ball draws it, a hit scares it, and so does fire.
    cases.add(run(level, "tadpole_tempt", List.of(), lake, List.of(tadpole(.5, 61, .5, 797L, young)),
      List.of(new MobAiOracle.Stand(new Vec3(8.5, 61, -3.5), "survival", "minecraft:slime_ball")), List.of(), 400));
    cases.add(run(level, "tadpole_hit", List.of(), lake, List.of(tadpole(.5, 61, .5, 809L, young)), watcher,
      List.of(new MobAiOracle.Hit(20, 0, 0, 2.0F)), 200));
    cases.add(run(level, "tadpole_burning", List.of(new Prep(0, 90, false, 0)), floor, List.of(tadpole(.5, 64, .5, 811L, young)),
      List.of(), List.of(), 120));
    // Grown, it becomes a frog (in a biome of no colour), unless its age is locked.
    level.biome = net.minecraft.core.Holder.direct(null);
    cases.add(run(level, "tadpole_grows", List.of(), lake, List.of(tadpole(.5, 60, .5, 821L, Map.of("age", 23960))), List.of(), List.of(), 40));
    cases.add(run(level, "tadpole_locked", List.of(), lake, List.of(tadpole(.5, 60, .5, 823L, Map.of("age", 23990, "age_locked", true))),
      List.of(), List.of(), 60));
  }

  static MobAiOracle.Spawn golem(long seed, Map<String, Object> data) {
    return new MobAiOracle.Spawn("minecraft:copper_golem", new Vec3(.5, 64, .5), 0, seed, data);
  }

  static MobAiOracle.Block chest(net.minecraft.world.level.block.Block chest, int x, int y, int z, Direction facing,
      net.minecraft.world.level.block.state.properties.ChestType type) {
    return new MobAiOracle.Block(x, y, z, chest.defaultBlockState().setValue(net.minecraft.world.level.block.ChestBlock.FACING, facing)
        .setValue(net.minecraft.world.level.block.ChestBlock.TYPE, type));
  }
  static MobAiOracle.Block chest(net.minecraft.world.level.block.Block chest, int x, int y, int z) {
    return chest(chest, x, y, z, Direction.NORTH, net.minecraft.world.level.block.state.properties.ChestType.SINGLE);
  }

  /** VMC-043m3: they carry items between chests. */
  static void couriers(Pasture level, JsonArray cases, List<MobAiOracle.Block> floor, List<MobAiOracle.Stand> watcher) throws Exception {
    var copper = Blocks.COPPER_CHEST.weathering().unaffected();
    var stone = Blocks.STONE.defaultBlockState();
    var dirt = net.minecraft.world.item.Items.DIRT; var stick = net.minecraft.world.item.Items.STICK;
    var pearl = net.minecraft.world.item.Items.ENDER_PEARL; var sword = net.minecraft.world.item.Items.IRON_SWORD;
    var soon = Map.<String, Object>of("rest", 5);
    // From one to the other until all is there, then it rests between looks.
    for (long seed : new long[]{1009L, 1013L}) {
      var plain = new ArrayList<>(floor);
      plain.add(chest(copper, 4, 64, 3)); plain.add(chest(Blocks.CHEST, -4, 64, -2));
      cases.add(run(level, "copper_golem_carries_" + seed, List.of(Stock.of(4, 64, 3, 3, dirt, 20, 7, stick, 2), Stock.of(-4, 64, -2)),
        List.of(), plain, List.of(golem(seed, soon)), watcher, List.of(), 1500));
    }
    // What a chest does not hold goes on to the next, a trapped one among
    // them; one takes only a part.
    var sorted = new ArrayList<>(floor);
    sorted.add(chest(copper, 0, 64, 5)); sorted.add(chest(Blocks.CHEST, 4, 64, 2));
    sorted.add(chest(Blocks.TRAPPED_CHEST, -3, 64, 2)); sorted.add(chest(Blocks.CHEST, 0, 64, -5));
    var full = new ArrayList<Object>();
    for (int i = 0; i < 27; i++) { full.add(i); full.add(i == 11 ? pearl : sword); full.add(i == 11 ? 9 : 1); }
    cases.add(run(level, "copper_golem_sorts", List.of(Stock.of(0, 64, 5, 0, pearl, 16, 1, stick, 1, 2, dirt, 30), Stock.of(4, 64, 2, full.toArray()),
      Stock.of(-3, 64, 2, 5, stick, 3), Stock.of(0, 64, -5, 0, pearl, 1, 26, dirt, 60)), List.of(), sorted, List.of(golem(1019L, soon)), List.of(), List.of(), 1800));
    // Joined chests are one, each way they stand.
    var left = net.minecraft.world.level.block.state.properties.ChestType.LEFT; var right = net.minecraft.world.level.block.state.properties.ChestType.RIGHT;
    var joined = new ArrayList<>(floor);
    joined.add(chest(copper, 5, 64, 0, Direction.WEST, right)); joined.add(chest(copper, 5, 64, 1, Direction.WEST, left));
    joined.add(chest(Blocks.CHEST, -1, 64, -4, Direction.SOUTH, right)); joined.add(chest(Blocks.CHEST, 0, 64, -4, Direction.SOUTH, left));
    joined.add(chest(Blocks.TRAPPED_CHEST, -5, 64, 3, Direction.EAST, left)); joined.add(chest(Blocks.TRAPPED_CHEST, -5, 64, 4, Direction.EAST, right));
    cases.add(run(level, "copper_golem_joined", List.of(Stock.of(5, 64, 0), Stock.of(5, 64, 1, 4, dirt, 18, 5, stick, 1),
      Stock.of(-1, 64, -4), Stock.of(0, 64, -4, 8, stick, 1), Stock.of(-5, 64, 3, 0, dirt, 1), Stock.of(-5, 64, 4)),
      List.of(), joined, List.of(golem(1021L, soon)), List.of(), List.of(), 1500));
    // Two at one chest: one waits.
    var shared = new ArrayList<>(floor);
    shared.add(chest(copper, 0, 64, 4)); shared.add(chest(Blocks.CHEST, 0, 64, -4));
    cases.add(run(level, "copper_golem_queues", List.of(Stock.of(0, 64, 4, 0, dirt, 64, 1, dirt, 64), Stock.of(0, 64, -4)), List.of(), shared,
      List.of(golem(1031L, soon), new MobAiOracle.Spawn("minecraft:copper_golem", new Vec3(2.5, 64, .5), 0, 1033L, soon),
        new MobAiOracle.Spawn("minecraft:copper_golem", new Vec3(-2.5, 64, -.5), 0, 1039L, soon)), List.of(), List.of(), 1200));
    // Shut by a block above, walled in, on a shelf too high, too far below;
    // and an empty one: no luck, and a rest.
    var shut = new ArrayList<>(floor);
    shut.add(chest(copper, 3, 64, 0)); shut.addAll(MobAiOracle.box(3, 65, 0, 3, 65, 0, stone));
    shut.add(chest(copper, 6, 64, 6)); shut.addAll(MobAiOracle.box(5, 64, 5, 7, 65, 5, stone)); shut.addAll(MobAiOracle.box(5, 64, 6, 5, 65, 7, stone));
    shut.addAll(MobAiOracle.box(7, 64, 6, 7, 65, 7, stone)); shut.addAll(MobAiOracle.box(6, 64, 7, 6, 65, 7, stone));
    shut.add(chest(copper, -4, 67, 4)); shut.add(chest(copper, -4, 65, -4)); shut.add(chest(copper, 0, 64, -8));
    cases.add(run(level, "copper_golem_no_luck", List.of(Stock.of(3, 64, 0, 0, dirt, 1), Stock.of(6, 64, 6, 0, dirt, 1), Stock.of(-4, 67, 4, 0, dirt, 1),
      Stock.of(-4, 65, -4), Stock.of(0, 64, -8)), List.of(), shut, List.of(golem(1049L, soon)), List.of(), List.of(), 1500));
    // A blow at the chest, and one with something in hand and nowhere to go.
    var home = new ArrayList<>(floor);
    home.add(chest(copper, 2, 64, 2));
    cases.add(run(level, "copper_golem_struck", List.of(Stock.of(2, 64, 2, 0, stick, 40)), List.of(), home, List.of(golem(1051L, soon)),
      List.of(new MobAiOracle.Stand(new Vec3(4.5, 64, 1.5), "survival", null)), List.of(new MobAiOracle.Hit(60, 0, 0, 1.0F)), 700));
  }

  /** VMC-043m2: copper golems. */
  static void golems(Pasture level, JsonArray cases) throws Exception {
    var stone = Blocks.STONE.defaultBlockState();
    var floor = MobAiOracle.floor(63, 12, stone);
    var young = Map.<String, Object>of();
    var watcher = List.of(new MobAiOracle.Stand(new Vec3(4.5, 64, 3.5), "creative", null));
    // It strolls about, looks at a player and looks for a chest there is none of.
    for (long seed : new long[]{827L, 829L, 839L})
      cases.add(run(level, "copper_golem_idle_" + seed, List.of(), floor, List.of(golem(seed, Map.of("rest", 60 + (int)(seed % 40)))),
        seed == 829L ? List.of() : watcher, List.of(), 600));
    // It panics as it is hit, or burns.
    cases.add(run(level, "copper_golem_hit", List.of(), floor, List.of(golem(853L, Map.of("weather", 2, "next_weather", -2))), watcher,
      List.of(new MobAiOracle.Hit(20, 0, 0, 2.0F)), 200));
    cases.add(run(level, "copper_golem_burning", List.of(new Prep(0, 90, false, 0)), floor, List.of(golem(857L, young)), List.of(), List.of(), 200));
    // Shut in behind doors, it opens them and closes them behind it.
    var hut = new ArrayList<>(floor);
    for (int x = -1; x <= 1; x += 2) for (int z = -1; z <= 1; z += 2) hut.addAll(MobAiOracle.box(x, 64, z, x, 66, z, stone));
    var door = Blocks.OAK_DOOR.defaultBlockState();
    var facing = net.minecraft.world.level.block.DoorBlock.FACING; var half = net.minecraft.world.level.block.DoorBlock.HALF;
    var upper = net.minecraft.world.level.block.state.properties.DoubleBlockHalf.UPPER;
    for (var way : List.of(net.minecraft.core.Direction.NORTH, net.minecraft.core.Direction.SOUTH, net.minecraft.core.Direction.WEST, net.minecraft.core.Direction.EAST)) {
      int x = way.getStepX(), z = way.getStepZ();
      var placed = door.setValue(facing, way.getOpposite());
      hut.addAll(MobAiOracle.box(x, 64, z, x, 64, z, placed));
      hut.addAll(MobAiOracle.box(x, 65, z, x, 65, z, placed.setValue(half, upper)));
    }
    for (long seed : new long[]{859L, 863L, 1009L, 1091L})
      cases.add(run(level, "copper_golem_doors_" + seed, List.of(new Prep(0, 60, false, 0)), hut, List.of(golem(seed, young)), List.of(), List.of(), 400));
    // Its next stages come, and its time to the first is drawn; waxed it stays.
    cases.add(run(level, "copper_golem_weathers", List.of(), floor,
      List.of(golem(877L, Map.of("next_weather", 1010)), new MobAiOracle.Spawn("minecraft:copper_golem", new Vec3(5.5, 64, .5), 0, 881L,
        Map.of("weather", 2, "next_weather", 1015)), new MobAiOracle.Spawn("minecraft:copper_golem", new Vec3(-5.5, 64, .5), 0, 883L,
        Map.of("weather", 1, "next_weather", -2))), List.of(), List.of(), 40));
    // Dying it weathers still (VMC-097d).
    cases.add(run(level, "copper_golem_dying", List.of(new Prep(0, 300, false, 0)), floor,
      List.of(golem(919L, Map.of("next_weather", 1228))), List.of(), List.of(), 238));
    // Oxidized for good it turns to a statue, where nothing is in its way.
    for (long seed : new long[]{887L, 907L})
      cases.add(run(level, "copper_golem_statue_" + seed, List.of(), floor,
        List.of(golem(seed, Map.of("weather", 3, "next_weather", 0)), new MobAiOracle.Spawn("minecraft:copper_golem", new Vec3(5.5, 64, .5), 135,
          seed + 1000, Map.of("weather", 3, "next_weather", 0))), List.of(), List.of(), 600));
    var snowy = new ArrayList<>(floor); snowy.addAll(MobAiOracle.floor(64, 12, Blocks.SNOW.defaultBlockState()));
    couriers(level, cases, floor, watcher);
    cases.add(run(level, "copper_golem_snowed", List.of(), snowy, List.of(golem(911L, Map.of("weather", 3, "next_weather", 0))), List.of(), List.of(), 600));
  }

  static JsonObject cases(Pasture level) throws Exception {
    var grass = Blocks.GRASS_BLOCK.defaultBlockState();
    var floor = MobAiOracle.floor(63, 12, grass);
    var cases = new JsonArray();
    var baby = Map.<String, Object>of("baby", true);
    var still = Map.<String, Object>of("no_ai", true);
    // Alone with a creative player it wanders and looks about.
    cases.add(run(level, "armadillo_idle", List.of(), floor, List.of(armadillo(.5, .5, 211L)),
      List.of(new MobAiOracle.Stand(new Vec3(5.5, 64, 3.5), "creative", null)), List.of(), 600));
    // A zombie that never leaves: it rolls up, stays in its shell and peeks.
    cases.add(run(level, "armadillo_zombie", List.of(), floor, List.of(armadillo(.5, .5, 223L),
      new MobAiOracle.Spawn("minecraft:zombie", new Vec3(4.5, 64, 2.5), 90, 227L, still)), List.of(), List.of(), 700));
    // One that wanders off and back: it unrolls as the danger passes.
    cases.add(run(level, "armadillo_zombie_wanders", List.of(), floor, List.of(armadillo(-5.5, .5, 229L),
      new MobAiOracle.Spawn("minecraft:zombie", new Vec3(1.5, 64, 1.5), 270, 233L)), List.of(), List.of(), 900));
    // A sprinting player scares it, a walking one does not.
    cases.add(run(level, "armadillo_sprinting", List.of(), floor, List.of(armadillo(.5, .5, 239L)),
      List.of(new MobAiOracle.Stand(new Vec3(5.5, 64, 3.5), "survival:sprinting", null)), List.of(), 200));
    cases.add(run(level, "armadillo_player", List.of(), floor, List.of(armadillo(.5, .5, 241L)),
      List.of(new MobAiOracle.Stand(new Vec3(4.5, 64, 3.5), "survival", null)), List.of(), 200));
    // Hit, it rolls up at once and takes less from the next hits; then it unrolls.
    cases.add(run(level, "armadillo_hit", List.of(), floor, List.of(armadillo(.5, .5, 251L)),
      List.of(new MobAiOracle.Stand(new Vec3(2.5, 64, 1.5), "survival", null)),
      List.of(new MobAiOracle.Hit(20, 0, 0, 2.0F), new MobAiOracle.Hit(60, 0, 0, 4.0F), new MobAiOracle.Hit(75, 0, 0, 3.0F)), 500));
    // Burning it panics, rolled up or not.
    cases.add(run(level, "armadillo_burning", List.of(new Prep(0, 130, false, 0)), floor, List.of(armadillo(.5, .5, 257L)),
      List.of(), List.of(), 300));
    cases.add(run(level, "armadillo_burning_scared", List.of(new Prep(0, 90, false, 0)), floor, List.of(armadillo(.5, .5, 263L),
      new MobAiOracle.Spawn("minecraft:zombie", new Vec3(3.5, 64, 2.5), 90, 269L, still)), List.of(), List.of(), 300));
    // Food tempts an adult and a baby, which comes closer.
    cases.add(run(level, "armadillo_tempt", List.of(), floor, List.of(armadillo(.5, .5, 271L), armadillo(-3.5, 2.5, 277L, baby)),
      List.of(new MobAiOracle.Stand(new Vec3(6.5, 64, -3.5), "survival", "minecraft:spider_eye")), List.of(), 300));
    // A baby keeps up with an adult.
    cases.add(run(level, "armadillo_baby", List.of(), floor, List.of(armadillo(8.5, .5, 281L), armadillo(-3.5, 2.5, 283L, baby)),
      List.of(), List.of(), 400));
    // Two in love breed.
    cases.add(run(level, "armadillo_breed", List.of(new Prep(0, 0, true, 0), new Prep(1, 0, true, 0)), floor,
      List.of(armadillo(-2.5, .5, 293L), armadillo(3.5, 2.5, 307L)), List.of(), List.of(), 300));
    // Its scute drops.
    cases.add(run(level, "armadillo_shed", List.of(new Prep(0, 0, false, 40)), floor, List.of(armadillo(.5, .5, 311L)),
      List.of(), List.of(), 80));
    // In water it does not roll up.
    var pool = new ArrayList<>(floor);
    pool.addAll(MobAiOracle.box(-4, 61, -4, 4, 61, 4, grass));
    pool.addAll(MobAiOracle.box(-4, 62, -4, 4, 63, 4, Blocks.WATER.defaultBlockState()));
    cases.add(run(level, "armadillo_swim", List.of(), pool, List.of(
      new MobAiOracle.Spawn("minecraft:armadillo", new Vec3(.5, 62.5, .5), 0, 313L),
      new MobAiOracle.Spawn("minecraft:zombie", new Vec3(5.5, 64, 2.5), 90, 317L, still)), List.of(), List.of(), 300));
    goats(level, cases);
    frogs(level, cases);
    tadpoles(level, cases);
    golems(level, cases);
    var out = new JsonObject(); out.addProperty("version", "26.3");
    out.addProperty("server_sha1", "33680f5f2ac32864d6d7cf5e56a705fdb3e05f4c"); out.add("cases", cases);
    return out;
  }

  public static void main(String[] args) throws Exception {
    if (!args[0].equals("cases")) throw new IllegalArgumentException("usage: BrainAnimalOracle cases OUT.json");
    var level = MobAiOracle.setup(Pasture.class);
    var shuffles = Collections.class.getDeclaredField("r");
    MobAiOracle.unsafe.putObject(MobAiOracle.unsafe.staticFieldBase(shuffles), MobAiOracle.unsafe.staticFieldOffset(shuffles), new Shuffles(level));
    var out = cases(level);
    Files.writeString(java.nio.file.Path.of(args[1]), new GsonBuilder().disableHtmlEscaping().serializeNulls().create().toJson(out));
    // The scenes must show every state, a peek and a scute; a leap, rams that
    // hit and a lost horn; a frog's croak, meals, spawn and pads.
    var text = out.toString();
    for (var needed : List.of("\"state\":1", "\"state\":2", "\"state\":3", "\"entity_event\":64", "\"entity_event\":18",
        "minecraft:armadillo_scute", "armadillo.hurt_reduced", "\"mid_jump\":true", "\"pose\":\"long_jumping\"",
        "goat.long_jump", "goat.screaming.long_jump", "goat.prepare_ram", "goat.ram_impact", "goat.screaming.ram_impact",
        "goat.horn_break", "\"instrument\"", "\"entity_event\":58", "\"child\"",
        "\"pose\":\"croaking\"", "\"pose\":\"using_tongue\"", "frog.long_jump", "frog.tongue", "frog.eat", "frog.lay_spawn", "\"pregnant\":true",
        "\"unreachable\":1", "tadpole.flop", "tadpole.grow_up", "\"add\":\"minecraft:frog\"",
        "copper_golem.step", "copper_golem_oxidized.step", "copper_golem_weathered.hurt", "copper_golem_become_statue",
        "copper_golem.no_item_get", "copper_golem.no_item_no_get", "copper_golem.item_drop", "copper_golem.item_no_drop", "wooden_door.close"))
      if (System.getProperty("valimc.tag_pack") == null && !text.contains(needed)) throw new AssertionError("no scene shows " + needed);
    System.out.println("PASS: " + out.getAsJsonArray("cases").size() + " vanilla traces of animals with brains");
  }
}
