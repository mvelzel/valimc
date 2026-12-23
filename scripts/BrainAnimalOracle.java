import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.animal.Animal;
import net.minecraft.world.entity.animal.armadillo.Armadillo;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.phys.Vec3;

/**
 * Animals with brains (VMC-043k) ticking whole, in MobAiOracle's probe level
 * and trace format (`MobAiOracle.run`): armadillos rolling up from what
 * scares them, peeking, unrolling, panicking, following food and parents,
 * breeding and shedding scutes. `cases OUT` writes the traces
 * `check_mob_ai.exs` replays.
 */
public class BrainAnimalOracle {
  /** What a scene sets on mob `index`: burning ticks, in love, ticks to its next scute (0: as drawn). */
  record Prep(int index, int fire, boolean love, int scute) {}

  static class Pasture extends MobAiOracle.Probe {
    List<Prep> preps;
    void prepare(Mob m, int index) {
      for (var p : preps) if (p.index == index) try {
        if (p.fire > 0) m.setRemainingFireTicks(p.fire);
        if (p.love) ((Animal)m).setInLoveTime(600);
        if (p.scute > 0) MobAiOracle.field(Armadillo.class, "scuteTime").setInt(m, p.scute);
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
    var out = new JsonObject(); out.addProperty("version", "26.3");
    out.addProperty("server_sha1", "33680f5f2ac32864d6d7cf5e56a705fdb3e05f4c"); out.add("cases", cases);
    return out;
  }

  public static void main(String[] args) throws Exception {
    if (!args[0].equals("cases")) throw new IllegalArgumentException("usage: BrainAnimalOracle cases OUT.json");
    var level = MobAiOracle.setup(Pasture.class);
    var out = cases(level);
    Files.writeString(java.nio.file.Path.of(args[1]), new GsonBuilder().disableHtmlEscaping().serializeNulls().create().toJson(out));
    // The scenes must show every state, a peek and a scute.
    var text = out.toString();
    for (var needed : List.of("\"state\":1", "\"state\":2", "\"state\":3", "\"entity_event\":64", "\"entity_event\":18",
        "minecraft:armadillo_scute", "armadillo.hurt_reduced"))
      if (!text.contains(needed)) throw new AssertionError("no scene shows " + needed);
    System.out.println("PASS: " + out.getAsJsonArray("cases").size() + " vanilla traces of animals with brains");
  }
}
