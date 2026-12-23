import java.util.*;
import com.google.gson.*;
import net.minecraft.world.entity.*;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.phys.Vec3;

/**
 * The mounts that are not horses in `AnimalOracle`'s scenes (VMC-046d), a stage
 * of their own (`mounts`): pigs and striders under a saddle, steered and spurred
 * on with a stick.
 */
public final class MountOracle {
  private MountOracle() {}

  /** How long the spurt of a pig or a strider lasts (`BOOST_TIME`). */
  static int boost(Mob m) {
    try {
      @SuppressWarnings("unchecked") var field = (net.minecraft.network.syncher.EntityDataAccessor<Integer>)MobAiOracle.field(
          m instanceof net.minecraft.world.entity.animal.pig.Pig ? net.minecraft.world.entity.animal.pig.Pig.class : net.minecraft.world.entity.monster.Strider.class, "DATA_BOOST_TIME").get(null);
      return m.getEntityData().get(field);
    } catch (Exception e) { throw new RuntimeException(e); }
  }

  /** Their own data in a trace. */
  static void data(Mob m, JsonObject o) {
    if (!(m instanceof ItemSteerable)) return;
    o.addProperty("saddle", m.isSaddled()); o.addProperty("boost_time", boost(m));
    if (m instanceof net.minecraft.world.entity.monster.Strider s) o.addProperty("suffocating", s.isSuffocating());
  }

  static AnimalOracle.Beast beast(String type, double x, double y, double z, long seed, int age, Map<String, Object> data) {
    return new AnimalOracle.Beast("minecraft:" + type, new Vec3(x, y, z), 0, seed, age, data);
  }

  static AnimalOracle.Act act(int tick, int mob, String what, String item) {
    return new AnimalOracle.Act(tick, mob, what, 0, 0, item == null ? null : "minecraft:" + item);
  }

  static void scenes(AnimalOracle.Farm level, List<MobAiOracle.Block> meadow, JsonArray cases) throws Exception {
    steered(level, meadow, cases);
  }

  public static void main(String[] args) throws Exception {
    var level = AnimalOracle.farm(AnimalOracle.boot());
    var cases = new JsonArray();
    scenes(level, MobAiOracle.floor(63, 12, Blocks.GRASS_BLOCK.defaultBlockState()), cases);
    var out = new JsonObject(); out.addProperty("version", "26.3"); out.add("cases", cases);
    for (var other : List.of("breeding", "spawns", "drops")) out.add(other, new JsonArray());
    java.nio.file.Files.writeString(java.nio.file.Path.of(args[0]), new GsonBuilder().disableHtmlEscaping().serializeNulls().create().toJson(out));
    System.out.println("PASS: " + cases.size() + " vanilla scenes of mounts.");
  }

  static void steered(AnimalOracle.Farm level, List<MobAiOracle.Block> meadow, JsonArray cases) throws Exception {
    var none = List.<AnimalOracle.Lead>of(); var still = List.<AnimalOracle.Walk>of();
    var stone = Blocks.STONE.defaultBlockState();
    long seed = 600;
    for (var type : List.of("pig", "strider")) {
      boolean pig = type.equals("pig");
      var stick = pig ? "carrot_on_a_stick" : "warped_fungus_on_a_stick";
      var food = pig ? "carrot" : "warped_fungus";
      var saddled = Map.<String, Object>of("saddle", true);
      var holder = List.of(new MobAiOracle.Stand(new Vec3(3.5, 64, 3.5), "survival", "minecraft:" + stick));
      var player = List.of(new MobAiOracle.Stand(new Vec3(3.5, 64, 3.5), "survival", null));
      // A saddle on a grown one and none on a young one; it is ridden, and shears take it off once nobody is.
      for (int young = 0; young < 2; young++) {
        var acts = new ArrayList<AnimalOracle.Act>(); int t = 5;
        // Only a server's own player brings a grown one in love.
        for (var thing : Arrays.asList("saddle", "saddle", "stick", stick, "shears", young == 0 ? "stick" : food, null, "saddle", null, "shears"))
          { acts.add(act(t, 0, "use", thing)); acts.add(act(t + 3, 0, "off", null)); t += 6; }
        cases.add(AnimalOracle.run(level, type + "_saddled_" + (young == 0 ? "adult" : "baby"), meadow,
            List.of(beast(type, .5, 64, .5, seed++, young == 0 ? 0 : -6000, Map.of())), player, acts, 80));
      }
      // Its rider steers while it holds the stick, in one hand or none, and
      // spurs it on, again only when the spurt is over.
      var acts = new ArrayList<AnimalOracle.Act>(); var drives = new ArrayList<AnimalOracle.Drive>();
      acts.add(act(3, 0, "ride", null));
      for (int at : List.of(12, 14, 200, 700, 1000)) acts.add(act(at, 0, "boost", null));
      for (int t = 6; t < 90; t++) drives.add(new AnimalOracle.Drive(t, 0, new Vec3(t < 60 ? 0.06 : 0, 0, t < 60 ? 0 : 0.05), t < 60 ? -90 : 0, 24, true));
      acts.add(act(100, 0, "swap", food)); acts.add(act(300, 0, "swap", stick)); acts.add(act(301, 0, "boost", null));
      acts.add(act(1200, 0, "off", null));
      acts.sort(Comparator.comparingInt(AnimalOracle.Act::tick));
      cases.add(AnimalOracle.run(level, type + "_steered", meadow, List.of(beast(type, -2.5, 64, .5, seed++, 0, saddled)), holder, acts, none, still, drives, 1300));
      // One without the stick stays on a pig that goes its own way.
      cases.add(AnimalOracle.run(level, type + "_carries", meadow, List.of(beast(type, .5, 64, .5, seed++, 0, saddled)), player,
          List.of(act(3, 0, "ride", null), act(250, 0, "off", null)), 300));
      // Down with its rider.
      cases.add(AnimalOracle.run(level, type + "_ridden_fall", meadow, List.of(beast(type, .5, 73, .5, seed++, 0, saddled)), player, List.of(act(0, 0, "ride", null)), 60));
      // Where one gets off: around it, up or down a step, under a low roof, or
      // on top of it.
      var stalls = new ArrayList<>(meadow); var beasts = new ArrayList<AnimalOracle.Beast>(); acts = new ArrayList<>();
      var stays = Map.<String, Object>of("saddle", true, "no_ai", true);
      var pick = new Random(77L);
      for (int i = 0; i < 12; i++) {
        int cx = -12 + i % 4 * 8, cz = -10 + i / 4 * 9;
        for (int dx = -2; dx <= 2; dx++) for (int dz = -2; dz <= 2; dz++) if (i > 0 && (Math.abs(dx) > 1 || Math.abs(dz) > 1 || dx != 0 || dz != 0)) {
          int kind = pick.nextInt(i < 6 ? 5 : 3);
          boolean near = Math.abs(dx) < 2 && Math.abs(dz) < 2;
          for (int h = 64; h < 64 + Math.min(kind, near ? 1 : 2); h++) stalls.add(new MobAiOracle.Block(cx + dx, h, cz + dz, stone));
          if (kind == 3) stalls.add(new MobAiOracle.Block(cx + dx, 65, cz + dz, stone));
          if (kind == 4) stalls.add(new MobAiOracle.Block(cx + dx, 64, cz + dz, i % 2 == 0 ? Blocks.OAK_FENCE.defaultBlockState() : Blocks.LAVA.defaultBlockState()));
        }
        beasts.add(new AnimalOracle.Beast("minecraft:" + type, new Vec3(cx + .5, 64, cz + .5), 45 * i + 7, 640L + i, 0, stays));
        acts.add(act(2 + i * 2, i, "ride", null)); acts.add(act(3 + i * 2, i, "off", null));
      }
      cases.add(AnimalOracle.run(level, type + "_dismounts", stalls, beasts, player, acts, 40));
    }
    // A strider across a lava pool, its rider on it, who gets off by the shore.
    var pool = new ArrayList<MobAiOracle.Block>();
    for (var b : meadow) if (Math.abs(b.x()) > 4 || Math.abs(b.z()) > 4) pool.add(b);
    for (int x = -4; x <= 4; x++) for (int z = -4; z <= 4; z++) {
      for (int y = 61; y <= 63; y++) pool.add(new MobAiOracle.Block(x, y, z, Blocks.LAVA.defaultBlockState()));
      pool.add(new MobAiOracle.Block(x, 60, z, stone));
    }
    var stick = List.of(new MobAiOracle.Stand(new Vec3(7.5, 64, 3.5), "survival", "minecraft:warped_fungus_on_a_stick"));
    var over = new ArrayList<AnimalOracle.Drive>();
    for (int t = 30; t < 75; t++) over.add(new AnimalOracle.Drive(t, 0, new Vec3(0.05, 0, 0), -90, 0, true));
    cases.add(AnimalOracle.run(level, "strider_over_lava", pool, List.of(beast("strider", .5, 63.5, .5, 660L, 0, Map.of("saddle", true))), stick,
        List.of(act(20, 0, "ride", null), act(40, 0, "boost", null), act(110, 0, "off", null)), none, still, over, 200));
  }
}
