import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.BlockPos;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.resources.Identifier;
import net.minecraft.world.effect.MobEffectInstance;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.phys.Vec3;

/**
 * Breezes (VMC-043m5) ticking whole, in MobAiOracle's probe level and trace
 * format, with CreakingOracle's players that move at set ticks: from afar and
 * near, behind walls, under a ceiling, over honey, fire and gaps, in water,
 * lifted and leaping higher, struck, and against an iron golem. `cases OUT`
 * writes the traces `check_mob_ai.exs` replays.
 */
public class BreezeOracle {
  /** Mob `mob` gets an effect before tick `tick`. */
  record Effect(int tick, int mob, String id, int duration, int amplifier) {}

  static class Cave extends CreakingOracle.Grove {
    List<Effect> effects = List.of();

    void before(int t) throws Exception {
      super.before(t);
      for (var e : effects) if (e.tick == t)
        made.get(e.mob).addEffect(new MobEffectInstance(BuiltInRegistries.MOB_EFFECT.get(Identifier.parse(e.id)).orElseThrow(), e.duration, e.amplifier));
    }

    void scene(JsonObject out) {
      super.scene(out);
      var list = new JsonArray();
      for (var e : effects) {
        var o = new JsonObject(); o.addProperty("tick", e.tick); o.addProperty("mob", e.mob); o.addProperty("id", e.id);
        o.addProperty("duration", e.duration); o.addProperty("amplifier", e.amplifier); list.add(o);
      }
      out.add("effects", list);
    }
  }

  static MobAiOracle.Spawn breeze(double x, double y, double z, long seed) { return new MobAiOracle.Spawn("minecraft:breeze", new Vec3(x, y, z), 0, seed); }
  static MobAiOracle.Stand stand(double x, double y, double z, String mode, float yaw) {
    return new MobAiOracle.Stand(new Vec3(x, y, z), mode, null, null, yaw, 0);
  }
  static CreakingOracle.Turn to(int tick, int player, double x, double y, double z, float yaw) {
    return new CreakingOracle.Turn(tick, player, yaw, 0, new Vec3(x, y, z), null);
  }

  static Cave level; static JsonArray cases = new JsonArray(); static long seed = 1009L;

  static void scene(String name, List<MobAiOracle.Block> blocks, List<MobAiOracle.Spawn> spawns, List<MobAiOracle.Stand> stands, List<CreakingOracle.Turn> turns,
      List<MobAiOracle.Hit> hits, List<Effect> effects, int ticks) throws Exception {
    level.effects = effects;
    cases.add(CreakingOracle.run(level, "breeze_" + name, false, turns, List.of(), blocks, spawns, stands, hits, ticks));
  }

  static void scene(String name, List<MobAiOracle.Block> blocks, MobAiOracle.Stand stand, int ticks, CreakingOracle.Turn... turns) throws Exception {
    scene(name, blocks, List.of(breeze(.5, 64, .5, seed += 4)), List.of(stand), List.of(turns), List.of(), List.of(), ticks);
  }

  static void cases() throws Exception {
    BlockState stone = Blocks.STONE.defaultBlockState(), water = Blocks.WATER.defaultBlockState();
    var floor = MobAiOracle.floor(63, 26, stone);
    // Nobody to fight: it slides about.
    scene("idle", floor, stand(6.5, 64, 3.5, "creative", 90), 900);
    // From afar, near, right beside it, and on the move.
    scene("fights", floor, stand(.5, 64, 12.5, "survival", 180), 700);
    scene("near", floor, stand(2.5, 64, 1.5, "survival", 40), 500);
    scene("chased", floor, stand(3.5, 64, .5, "survival", 90), 500, to(60, 0, -5.5, 64, 4.5, 20), to(130, 0, 6.5, 64, -8.5, -120), to(200, 0, .5, 64, .5, 0),
      to(280, 0, 14.5, 64, 14.5, 135), to(360, 0, -14.5, 64, -10.5, -45), to(420, 0, 3.5, 64, 3.5, 10));
    // Too far to shoot, then out of its reach, and back.
    scene("far", floor, stand(.5, 64, 21.5, "survival", 180), 500, to(200, 0, .5, 64, 25.9, 180), to(330, 0, -9.5, 64, 9.5, 180));
    // Behind a wall it forgets whom it does not see for five seconds.
    var wall = MobAiOracle.scene(floor, MobAiOracle.box(-24, 64, 5, 24, 72, 5, stone));
    scene("hidden", wall, stand(.5, 64, 3.5, "survival", 180), 600, to(80, 0, .5, 64, 12.5, 180), to(400, 0, 6.5, 64, 2.5, 90));
    // Under a low ceiling it cannot jump.
    var low = MobAiOracle.scene(floor, MobAiOracle.box(-26, 67, -26, 26, 67, 26, stone));
    scene("ceiling", low, stand(.5, 64, 9.5, "survival", 180), 500);
    // Honey holds it down; fire, magma, cacti and powder snow are no place to land.
    var honey = MobAiOracle.scene(floor, MobAiOracle.box(-3, 64, -3, 3, 64, 3, Blocks.HONEY_BLOCK.defaultBlockState()));
    scene("honey", honey, stand(.5, 64, 9.5, "survival", 180), 300);
    var perils = new ArrayList<>(floor); var kinds = List.of(Blocks.MAGMA_BLOCK, Blocks.CACTUS, Blocks.WITHER_ROSE, Blocks.CAMPFIRE, Blocks.STONE, Blocks.GLASS);
    for (int x = -14; x <= 14; x++) for (int z = 5; z <= 26; z++) {
      var block = kinds.get(Math.floorMod(x * 3 + z * 5, kinds.size()));
      if (block == Blocks.MAGMA_BLOCK || block == Blocks.GLASS) perils.add(new MobAiOracle.Block(x, 63, z, block.defaultBlockState()));
      else if (block != Blocks.STONE) perils.add(new MobAiOracle.Block(x, 64, z, block.defaultBlockState()));
    }
    scene("perils", perils, stand(.5, 64, 14.5, "survival", 180), 260);
    // Pillars and gaps: behind its target there may be nothing at all, or a step up.
    var broken = new ArrayList<MobAiOracle.Block>();
    for (int x = -20; x <= 20; x++) for (int z = -20; z <= 20; z++) {
      int h = Math.floorMod(x / 4 * 7 + z / 4 * 5, 5);
      if (h == 4 && Math.abs(x) + Math.abs(z) > 4) continue;
      broken.addAll(MobAiOracle.box(x, 63, z, x, 63 + (Math.abs(x) + Math.abs(z) > 5 ? h % 3 : 0), z, stone));
    }
    scene("broken", broken, stand(.5, 65, 10.5, "survival", 180), 500);
    scene("above", MobAiOracle.scene(floor, MobAiOracle.box(6, 64, -2, 12, 69, 4, stone)), stand(8.5, 70, 1.5, "survival", 90), 400);
    // Deep water it swims and leaps out of, and a puddle.
    var lake = MobAiOracle.scene(MobAiOracle.floor(59, 20, stone), MobAiOracle.box(-20, 60, -20, 20, 63, 20, water), MobAiOracle.box(6, 60, -20, 20, 63, 20, stone));
    scene("deep", lake, List.of(breeze(.5, 62, .5, 1301L)), List.of(stand(10.5, 64, 1.5, "survival", 90)), List.of(), List.of(), List.of(), 500);
    var puddle = MobAiOracle.scene(floor, MobAiOracle.box(-6, 64, -6, 6, 64, 6, water));
    scene("puddle", puddle, stand(.5, 64, 10.5, "survival", 180), 400);
    // Struck, it jumps again sooner.
    scene("struck", floor, List.of(breeze(.5, 64, .5, 1303L)), List.of(stand(.5, 64, 9.5, "survival", 180)), List.of(),
      List.of(new MobAiOracle.Hit(30, 0, 0, 2.0F), new MobAiOracle.Hit(75, 0, 0, 3.0F), new MobAiOracle.Hit(120, 0, 0, 4.0F), new MobAiOracle.Hit(200, 0, 0, 5.0F),
        new MobAiOracle.Hit(300, 0, 0, 6.0F)), List.of(), 340);
    // Struck by one it did not see.
    scene("stirred", MobAiOracle.scene(floor, MobAiOracle.box(-6, 64, 3, 6, 70, 3, stone)), List.of(breeze(.5, 64, .5, 1307L)),
      List.of(stand(.5, 64, 8.5, "survival", 180)), List.of(), List.of(new MobAiOracle.Hit(50, 0, 0, 2.0F), new MobAiOracle.Hit(90, 0, 0, 2.0F)), List.of(), 300);
    // Lifted it shoots; a leap goes higher with a jump boost.
    scene("lifted", floor, List.of(breeze(.5, 64, .5, 1319L)), List.of(stand(.5, 64, 9.5, "survival", 180)), List.of(), List.of(),
      List.of(new Effect(2, 0, "minecraft:levitation", 90, 0)), 300);
    scene("boosted", floor, List.of(breeze(.5, 64, .5, 1321L)), List.of(stand(.5, 64, 9.5, "survival", 180)), List.of(), List.of(),
      List.of(new Effect(5, 0, "minecraft:jump_boost", 600, 2)), 300);
    // Two players and two breezes.
    scene("two", floor, List.of(breeze(.5, 64, .5, 1327L), breeze(-4.5, 64, 2.5, 1361L)), List.of(stand(.5, 64, 9.5, "survival", 180), stand(-9.5, 64, -5.5, "survival", 0)),
      List.of(new CreakingOracle.Turn(250, 0, 180, 0, null, "creative")), List.of(), List.of(), 500);
    // An iron golem, which looks for a village on the way.
    level.poi = VillageOracle.poiManager(level);
    scene("golem", floor, List.of(breeze(.5, 64, .5, 1367L), new MobAiOracle.Spawn("minecraft:iron_golem", new Vec3(8.5, 64, 6.5), 130, 1373L)),
      List.of(), List.of(), List.of(), List.of(), 500);
  }

  public static void main(String[] args) throws Exception {
    if (!args[0].equals("cases")) throw new IllegalArgumentException("usage: BreezeOracle cases OUT.json");
    level = MobAiOracle.setup(Cave.class);
    level.effects = List.of();
    cases();
    var out = new JsonObject(); out.addProperty("version", "26.3");
    out.addProperty("server_sha1", "33680f5f2ac32864d6d7cf5e56a705fdb3e05f4c"); out.add("cases", cases);
    var text = new GsonBuilder().disableHtmlEscaping().serializeNulls().create().toJson(out);
    Files.writeString(java.nio.file.Path.of(args[1]), text);
    for (var needed : List.of("\"pose\":\"inhaling\"", "\"pose\":\"long_jumping\"", "\"pose\":\"shooting\"", "\"pose\":\"sliding\"", "minecraft:breeze_wind_charge",
        "breeze.charge", "breeze.jump", "breeze.land", "breeze.inhale", "breeze.shoot", "breeze.slide", "breeze.hurt", "breeze.death"))
      if (!text.contains(needed)) throw new AssertionError("no scene shows " + needed);
    for (var c : cases) {
      var o = c.getAsJsonObject(); var poses = new TreeMap<String, Integer>(); int shots = 0;
      for (var t : o.getAsJsonArray("ticks")) for (var m : t.getAsJsonArray()) {
        var r = m.getAsJsonObject(); var d = r.getAsJsonObject("data");
        if (d != null && d.has("pose")) poses.merge(d.get("pose").getAsString(), 1, Integer::sum);
        for (var s : r.getAsJsonArray("sounds")) if (s.getAsJsonObject().has("add")) shots++;
      }
      System.out.println(o.get("name").getAsString() + " " + poses + " shots " + shots);
    }
    System.out.println("PASS: " + cases.size() + " vanilla traces of breezes");
  }
}
