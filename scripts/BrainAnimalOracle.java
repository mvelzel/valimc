import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.animal.Animal;
import net.minecraft.world.entity.ai.memory.MemoryModuleType;
import net.minecraft.world.entity.animal.armadillo.Armadillo;
import net.minecraft.world.entity.animal.goat.Goat;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.phys.Vec3;

/**
 * Animals with brains (VMC-043k) ticking whole, in MobAiOracle's probe level
 * and trace format (`MobAiOracle.run`): armadillos rolling up from what
 * scares them, peeking, unrolling, panicking, following food and parents,
 * breeding and shedding scutes; goats leaping over ledges, ramming players,
 * mobs and logs, and what they do between. `cases OUT` writes the traces
 * `check_mob_ai.exs` replays.
 */
public class BrainAnimalOracle {
  /**
   * What a scene sets on mob `index`: burning ticks, in love, ticks to its next
   * scute (0: as drawn); a goat's cooldowns before its next long jump and ram
   * (0: none) and whether it screams.
   */
  record Prep(int index, int fire, boolean love, int scute, int jump, int ram, boolean screams) {
    Prep(int index, int fire, boolean love, int scute) { this(index, fire, love, scute, 0, 0, false); }
    static Prep goat(int index, int jump, int ram) { return new Prep(index, 0, false, 0, jump, ram, false); }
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
    }
    // Peeks and hearts are its own row's.
    public void broadcastEntityEvent(Entity e, byte b) {
      if (!(e instanceof Mob m) || !MobAiOracle.brainAnimal(m)) { super.broadcastEntityEvent(e, b); return; }
      var o = new JsonObject(); o.addProperty("entity_event", (int)b);
      sounds.computeIfAbsent(e, k -> new ArrayList<>()).add(o);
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
      if (e instanceof Animal || e instanceof ExperienceOrb) return true;
      return super.addFreshEntity(e);
    }
  }

  static JsonObject run(Pasture level, String name, List<Prep> preps, List<MobAiOracle.Block> blocks, List<MobAiOracle.Spawn> spawns,
      List<MobAiOracle.Stand> stands, List<MobAiOracle.Hit> hits, int ticks) throws Exception {
    level.preps = preps;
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
    // hit and a lost horn.
    var text = out.toString();
    for (var needed : List.of("\"state\":1", "\"state\":2", "\"state\":3", "\"entity_event\":64", "\"entity_event\":18",
        "minecraft:armadillo_scute", "armadillo.hurt_reduced", "\"mid_jump\":true", "\"pose\":\"long_jumping\"",
        "goat.long_jump", "goat.screaming.long_jump", "goat.prepare_ram", "goat.ram_impact", "goat.screaming.ram_impact",
        "goat.horn_break", "\"instrument\"", "\"entity_event\":58", "\"child\""))
      if (!text.contains(needed)) throw new AssertionError("no scene shows " + needed);
    System.out.println("PASS: " + out.getAsJsonArray("cases").size() + " vanilla traces of animals with brains");
  }
}
