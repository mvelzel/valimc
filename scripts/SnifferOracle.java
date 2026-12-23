import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.ai.memory.MemoryModuleType;
import net.minecraft.world.entity.animal.Animal;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.phys.Vec3;

/**
 * Sniffers (VMC-043l1) ticking whole, in MobAiOracle's probe level and trace
 * format (`MobAiOracle.run`): scenting, sniffing out a place, digging up a
 * seed, rising and being glad, and everything that stops them. `cases OUT`
 * writes the traces `check_mob_ai.exs` replays.
 */
public class SnifferOracle {
  /** What a scene sets on mob `index`: burning ticks, in love. */
  record Prep(int index, int fire, boolean love) {}

  static class Meadow extends MobAiOracle.Probe {
    List<Prep> preps;
    void prepare(Mob m, int index) {
      for (var p : preps) if (p.index == index) {
        if (p.fire > 0) m.setRemainingFireTicks(p.fire);
        if (p.love) ((Animal)m).setInLoveTime(600);
      }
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
    public void broadcastEntityEvent(Entity e, byte b) {
      if (!(e instanceof Mob m) || !MobAiOracle.brainAnimal(m)) { super.broadcastEntityEvent(e, b); return; }
      var o = new JsonObject(); o.addProperty("entity_event", (int)b);
      sounds.computeIfAbsent(e, k -> new ArrayList<>()).add(o);
    }
    // The orbs of a birth are AnimalOracle's to compare.
    public boolean addFreshEntity(Entity e) {
      return e instanceof ExperienceOrb || super.addFreshEntity(e);
    }
  }

  static JsonObject run(Meadow level, String name, List<Prep> preps, List<MobAiOracle.Block> blocks, List<MobAiOracle.Spawn> spawns,
      List<MobAiOracle.Stand> stands, List<MobAiOracle.Hit> hits, int ticks) throws Exception {
    level.preps = preps;
    return MobAiOracle.run(level, name, blocks, spawns, stands, hits, ticks);
  }

  static MobAiOracle.Spawn sniffer(double x, double y, double z, long seed) { return sniffer(x, y, z, seed, Map.of()); }
  static MobAiOracle.Spawn sniffer(double x, double y, double z, long seed, Map<String, Object> data) {
    return new MobAiOracle.Spawn("minecraft:sniffer", new Vec3(x, y, z), 0, seed, data);
  }

  static JsonObject cases(Meadow level) throws Exception {
    var grass = Blocks.GRASS_BLOCK.defaultBlockState();
    var stone = Blocks.STONE.defaultBlockState();
    var floor = MobAiOracle.floor(63, 20, grass);
    var cases = new JsonArray();
    var baby = Map.<String, Object>of("baby", true);
    // It sniffs, searches, digs, rises and is glad, then keeps to its cooldown.
    cases.add(run(level, "sniffer_dig", List.of(), floor, List.of(sniffer(.5, 64, .5, 503L)),
      List.of(new MobAiOracle.Stand(new Vec3(9.5, 64, 3.5), "creative", null)), List.of(), 1500));
    cases.add(run(level, "sniffer_dig_alone", List.of(), floor, List.of(sniffer(.5, 64, .5, 509L)), List.of(), List.of(), 1200));
    // On stone it finds nothing to dig.
    cases.add(run(level, "sniffer_stone", List.of(), MobAiOracle.floor(63, 20, stone), List.of(sniffer(.5, 64, .5, 521L)), List.of(), List.of(), 700));
    // Few places to dig, steps and a wall between.
    var steps = MobAiOracle.scene(MobAiOracle.floor(63, 20, stone), MobAiOracle.box(5, 64, -20, 20, 64, 20, grass),
      MobAiOracle.box(-6, 64, -6, -6, 66, 8, stone));
    cases.add(run(level, "sniffer_steps", List.of(), steps, List.of(sniffer(.5, 64, .5, 523L)), List.of(), List.of(), 1200));
    // Hit while it searches or digs (as it did above), it panics and forgets it.
    var far = List.of(new MobAiOracle.Stand(new Vec3(60.5, 64, 60.5), "creative", null));
    cases.add(run(level, "sniffer_hit_searching", List.of(), steps, List.of(sniffer(.5, 64, .5, 523L)), far, List.of(new MobAiOracle.Hit(380, 0, 0, 1.0F)), 800));
    cases.add(run(level, "sniffer_hit_digging", List.of(), steps, List.of(sniffer(.5, 64, .5, 523L)), far, List.of(new MobAiOracle.Hit(540, 0, 0, 1.0F)), 900));
    // Burning it runs, for water if there is any.
    cases.add(run(level, "sniffer_burning", List.of(new Prep(0, 120, false)), floor, List.of(sniffer(.5, 64, .5, 547L)), List.of(), List.of(), 400));
    var pond = MobAiOracle.scene(floor, MobAiOracle.box(4, 62, -4, 9, 62, 4, grass), MobAiOracle.box(4, 63, -4, 9, 63, 4, Blocks.WATER.defaultBlockState()));
    cases.add(run(level, "sniffer_burning_pond", List.of(new Prep(0, 200, false)), pond, List.of(sniffer(.5, 64, .5, 557L)), List.of(), List.of(), 400));
    // Torchflower seeds tempt an adult and a snifflet.
    cases.add(run(level, "sniffer_tempt", List.of(), floor, List.of(sniffer(.5, 64, .5, 563L), sniffer(-4.5, 64, 3.5, 569L, baby)),
      List.of(new MobAiOracle.Stand(new Vec3(8.5, 64, -3.5), "survival", "minecraft:torchflower_seeds")), List.of(), 400));
    // A snifflet scents but does not dig.
    cases.add(run(level, "snifflet", List.of(), floor, List.of(sniffer(.5, 64, .5, 571L, baby)),
      List.of(new MobAiOracle.Stand(new Vec3(4.5, 64, 3.5), "survival", null)), List.of(), 700));
    // Two in love leave an egg.
    cases.add(run(level, "sniffer_breed", List.of(new Prep(0, 0, true), new Prep(1, 0, true)), floor,
      List.of(sniffer(-3.5, 64, .5, 577L), sniffer(3.5, 64, 2.5, 587L)), List.of(), List.of(), 400));
    // In water it swims, and does not sniff.
    var lake = MobAiOracle.scene(MobAiOracle.floor(59, 14, stone), MobAiOracle.box(-14, 60, -14, 14, 62, 14, Blocks.WATER.defaultBlockState()),
      MobAiOracle.box(8, 60, -14, 14, 62, 14, grass));
    cases.add(run(level, "sniffer_swim", List.of(), lake, List.of(sniffer(.5, 61, .5, 593L)), List.of(), List.of(), 700));
    // Two dig side by side.
    cases.add(run(level, "sniffer_two", List.of(), floor, List.of(sniffer(-4.5, 64, .5, 599L), sniffer(4.5, 64, 2.5, 601L)), List.of(), List.of(), 1200));
    var out = new JsonObject(); out.addProperty("version", "26.3");
    out.addProperty("server_sha1", "33680f5f2ac32864d6d7cf5e56a705fdb3e05f4c"); out.add("cases", cases);
    return out;
  }

  public static void main(String[] args) throws Exception {
    if (!args[0].equals("cases")) throw new IllegalArgumentException("usage: SnifferOracle cases OUT.json");
    var level = MobAiOracle.setup(Meadow.class);
    var out = cases(level);
    var text = new GsonBuilder().disableHtmlEscaping().serializeNulls().create().toJson(out);
    Files.writeString(java.nio.file.Path.of(args[1]), text);
    // The scenes must show every state, a seed and an egg.
    for (int s = 1; s <= 6; s++) if (!text.contains("\"state\":" + s + ",")) throw new AssertionError("no scene shows state " + s);
    for (var needed : List.of("sniffer.drop_seed", "sniffer.digging_stop", "\"entity_event\":63", "\"entity_event\":18", "minecraft:sniffer_egg", "\"is_panicking\""))
      if (!text.contains(needed)) throw new AssertionError("no scene shows " + needed);
    for (var c : out.getAsJsonArray("cases")) {
      var o = c.getAsJsonObject(); var states = new TreeMap<Integer, Integer>();
      for (var t : o.getAsJsonArray("ticks")) states.merge(t.getAsJsonArray().get(0).getAsJsonObject().getAsJsonObject("data").get("state").getAsInt(), 1, Integer::sum);
      System.out.println(o.get("name").getAsString() + " " + states);
    }
    System.out.println("PASS: " + out.getAsJsonArray("cases").size() + " vanilla traces of sniffers");
  }
}
