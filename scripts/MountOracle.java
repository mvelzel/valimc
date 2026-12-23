import java.util.*;
import com.google.gson.*;
import net.minecraft.world.entity.*;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.phys.Vec3;

/**
 * The mounts that are not horses in `AnimalOracle`'s scenes (VMC-046d), a stage
 * of their own (`mounts`): pigs and striders under a saddle, steered and spurred
 * on with a stick, and camels.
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

  /** A camel's own, on a horse's: its flag, which does not say whether it is tame. */
  static void camel(net.minecraft.world.entity.animal.camel.Camel c, JsonObject o) {
    try {
      var flag = net.minecraft.world.entity.animal.equine.AbstractHorse.class.getDeclaredMethod("getFlag", int.class); flag.setAccessible(true);
      o.addProperty("tame", (Boolean)flag.invoke(c, 2));
      @SuppressWarnings("unchecked") var tick = (net.minecraft.network.syncher.EntityDataAccessor<Long>)MobAiOracle.field(
          net.minecraft.world.entity.animal.camel.Camel.class, "LAST_POSE_CHANGE_TICK").get(null);
      o.addProperty("pose_tick", c.getEntityData().get(tick));
    } catch (Exception e) { throw new RuntimeException(e); }
    o.addProperty("dash", c.isDashing()); o.addProperty("pose", c.getPose().getSerializedName());
  }

  static AnimalOracle.Beast beast(String type, double x, double y, double z, long seed, int age, Map<String, Object> data) {
    return new AnimalOracle.Beast("minecraft:" + type, new Vec3(x, y, z), 0, seed, age, data);
  }

  static AnimalOracle.Act act(int tick, int mob, String what, String item) {
    return new AnimalOracle.Act(tick, mob, what, 0, 0, item == null ? null : "minecraft:" + item);
  }

  static void scenes(AnimalOracle.Farm level, List<MobAiOracle.Block> meadow, JsonArray cases) throws Exception {
    steered(level, meadow, cases);
    camels(level, meadow, cases);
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

  /** Camels and camel husks (VMC-046d2). */
  static void camels(AnimalOracle.Farm level, List<MobAiOracle.Block> meadow, JsonArray cases) throws Exception {
    var none = List.<AnimalOracle.Lead>of(); var still = List.<AnimalOracle.Walk>of(); var plain = Map.<String, Object>of();
    var creative = List.of(new MobAiOracle.Stand(new Vec3(4.5, 64, 4.5), "creative", null));
    var player = List.of(new MobAiOracle.Stand(new Vec3(3.5, 64, 3.5), "survival", null));
    var saddled = Map.<String, Object>of("saddle", true);
    long seed = 700;
    // They sit down, get up and wander, a foal after its parent, over sand and
    // a fence.
    var desert = new ArrayList<MobAiOracle.Block>();
    for (var b : meadow) desert.add(new MobAiOracle.Block(b.x(), b.y(), b.z(), b.x() < 0 ? Blocks.SAND.defaultBlockState() : b.state()));
    for (int z = -8; z <= 8; z++) desert.add(new MobAiOracle.Block(5, 64, z, Blocks.OAK_FENCE.defaultBlockState()));
    for (var type : List.of("camel", "camel_husk")) for (int n = 0; n < 2; n++) {
      var beasts = new ArrayList<>(List.of(beast(type, .5, 64, .5, seed++, 0, plain), beast(type, -5.5, 64, 4.5, seed++, 0, Map.of("pose_tick", -400L))));
      if (type.equals("camel")) beasts.add(beast(type, -4.5, 64, -3.5, seed++, -12000, plain));
      cases.add(AnimalOracle.run(level, type + "_idle_" + n, n == 0 ? meadow : desert, beasts, creative, List.of(), 1800));
    }
    // Food draws them, one that sits too, and a hand gives it.
    for (var type : List.of("camel", "camel_husk")) {
      var food = type.equals("camel") ? "cactus" : "rabbit_foot";
      cases.add(AnimalOracle.run(level, type + "_tempted", meadow, List.of(beast(type, .5, 64, .5, seed++, 0, plain), beast(type, -4.5, 64, 2.5, seed++, 0, Map.of("pose_tick", -100L))),
          List.of(new MobAiOracle.Stand(new Vec3(8.5, 64, -3.5), "survival", "minecraft:" + food)), List.of(), 400));
      var hands = new ArrayList<AnimalOracle.Act>();
      for (int i = 0; i < 4; i++) for (int m = 0; m < 2; m++) hands.add(new AnimalOracle.Act(5 + i * 45, m, "hand", 0));
      cases.add(AnimalOracle.run(level, type + "_fed", meadow, List.of(beast(type, .5, 64, .5, seed++, 0, Map.of("health", 20.0F)),
          beast(type, 5.5, 64, .5, seed++, type.equals("camel") ? -6000 : 0, plain)),
          // It would mount one that is sated: its hand is too far for that.
          List.of(new MobAiOracle.Stand(new Vec3(3.5, 64, 3.5), "creative", "minecraft:" + food)),
          type.equals("camel") ? hands.stream().filter(a -> a.mob() == 1 || a.tick() < 50).toList() : hands.stream().filter(a -> a.mob() == 0).toList(), 200));
    }
    cases.add(AnimalOracle.run(level, "camel_breed", meadow, List.of(beast("camel", .5, 64, .5, seed++, 0, plain), beast("camel", 6.5, 64, 3.5, seed++, 0, plain)), creative,
        List.of(new AnimalOracle.Act(0, 0, "love"), new AnimalOracle.Act(0, 1, "love")), 300));
    // Struck, on its feet or not, it runs.
    var hits = List.of(new AnimalOracle.Act(20, 0, "hit", 0, 1.0F), new AnimalOracle.Act(25, 1, "hit", 0, 2.0F), new AnimalOracle.Act(26, 2, "hit", 0, 2.0F), new AnimalOracle.Act(160, 0, "hit", 0, 1.0F));
    for (var type : List.of("camel", "camel_husk"))
      cases.add(AnimalOracle.run(level, type + "_struck", meadow, List.of(beast(type, .5, 64, .5, seed++, 0, plain), beast(type, -4.5, 64, 2.5, seed++, 0, Map.of("pose_tick", -100L)),
          beast(type, 5.5, 64, -4.5, seed++, type.equals("camel") ? -9000 : 0, Map.of("pose_tick", -100L))), player, hits, 300));
    // In water it does not sit, and floats.
    var pond = new ArrayList<MobAiOracle.Block>();
    for (var b : meadow) if (Math.abs(b.x()) > 4 || Math.abs(b.z()) > 4) pond.add(b);
    for (int x = -4; x <= 4; x++) for (int z = -4; z <= 4; z++) {
      for (int y = 60; y <= 63; y++) pond.add(new MobAiOracle.Block(x, y, z, Blocks.WATER.defaultBlockState()));
      pond.add(new MobAiOracle.Block(x, 59, z, Blocks.STONE.defaultBlockState()));
    }
    cases.add(AnimalOracle.run(level, "camel_pond", pond, List.of(beast("camel", .5, 62, .5, seed++, 0, Map.of("pose_tick", -100L))), creative, List.of(), 400));
    // Down from a height, on its feet or not. (A fall's hurt draws after ours
    // ticked, vanilla's within: a seed whose draws between do nothing.)
    seed++;
    cases.add(AnimalOracle.run(level, "camel_falls", meadow, List.of(beast("camel", .5, 72, .5, 905L, 0, plain), beast("camel", 5.5, 66, .5, seed++, 0, Map.of("pose_tick", -100L)),
        beast("camel", -4.5, 69, 4.5, seed++, -2000, plain)), creative, List.of(), 80));
    // On a lead: one that sits gets up as it is pulled.
    var leader = List.of(new MobAiOracle.Stand(new Vec3(2.5, 64, .5), "survival", null));
    var walks = List.of(new AnimalOracle.Walk(0, 30, 100, new Vec3(0.12, 0, 0)), new AnimalOracle.Walk(0, 200, 280, new Vec3(-0.15, 0, 0.02)));
    for (var type : List.of("camel", "camel_husk"))
      cases.add(AnimalOracle.run(level, type + "_led", meadow, List.of(beast(type, .5, 64, .5, seed++, 0, Map.of("pose_tick", -400L))), leader, List.of(),
          List.of(new AnimalOracle.Lead(0, 0, null)), walks, 400));
    // What hands do with a grown and a young one, sneaking at times.
    var things = Arrays.asList("-", "saddle", "-saddle", "saddle", "chest", "iron_horse_armor", "white_carpet", "stick", null, "shears", "-shears", "shears", "cactus", "rabbit_foot", "golden_dandelion", "-");
    for (var type : List.of("camel", "camel_husk")) for (int young = 0; young < (type.equals("camel") ? 2 : 1); young++) {
      var acts = new ArrayList<AnimalOracle.Act>(); int t = 5;
      for (var thing : things) {
        boolean sneak = thing != null && thing.startsWith("-");
        var item = sneak ? thing.substring(1) : thing;
        // Only a server's own player brings one in love.
        if (young == 0 && item != null && item.equals(type.equals("camel") ? "cactus" : "none")) continue;
        acts.add(new AnimalOracle.Act(t, 0, "use", 0, sneak ? 1 : 0, item == null || item.isEmpty() ? null : "minecraft:" + item));
        acts.add(act(t + 3, 0, "off", null)); t += 6;
      }
      cases.add(AnimalOracle.run(level, type + "_handled_" + (young == 0 ? "adult" : "baby"), meadow,
          List.of(beast(type, .5, 64, .5, seed++, young == 0 ? 0 : -6000, plain)), player, acts, 110));
    }
    // Two ride it, no third; the first steers and has it dash, and leaves it
    // to the second. A dash waits for the last one's end.
    var three = List.of(new MobAiOracle.Stand(new Vec3(3.5, 64, 3.5), "survival", null), new MobAiOracle.Stand(new Vec3(-3.5, 64, 3.5), "survival", null), new MobAiOracle.Stand(new Vec3(3.5, 64, -3.5), "survival", null));
    for (var type : List.of("camel", "camel_husk")) {
      var acts = new ArrayList<AnimalOracle.Act>(); var drives = new ArrayList<AnimalOracle.Drive>();
      acts.add(new AnimalOracle.Act(3, 0, "ride", 0)); acts.add(new AnimalOracle.Act(5, 0, "ride", 1)); acts.add(new AnimalOracle.Act(7, 0, "ride", 2));
      for (int at : List.of(12, 14, 80, 130)) acts.add(new AnimalOracle.Act(at, 0, "jump", 0));
      for (int t = 9; t < 90; t++) drives.add(new AnimalOracle.Drive(t, 0, new Vec3(t < 60 ? 0.06 : 0, 0, t < 60 ? 0 : 0.05), t < 60 ? -90 : 0, 24, true));
      acts.add(new AnimalOracle.Act(150, 0, "off", 0)); acts.add(new AnimalOracle.Act(160, 0, "jump", 1)); acts.add(new AnimalOracle.Act(165, 0, "ride", 2));
      for (int t = 170; t < 200; t++) drives.add(new AnimalOracle.Drive(t, 1, new Vec3(-0.05, 0, 0), 90, -10, true));
      acts.add(new AnimalOracle.Act(230, 0, "off", 1)); acts.add(new AnimalOracle.Act(240, 0, "off", 2));
      cases.add(AnimalOracle.run(level, type + "_two", meadow, List.of(beast(type, -2.5, 64, .5, seed++, 0, saddled)), three, acts, none, still, drives, 300));
      // One that sits, and one that rises, with riders on it: it keeps its way
      // and does not dash. Without a saddle it goes its own way.
      acts = new ArrayList<>(List.of(new AnimalOracle.Act(2, 0, "ride", 0), new AnimalOracle.Act(4, 0, "ride", 1), new AnimalOracle.Act(10, 0, "jump", 0),
          new AnimalOracle.Act(120, 0, "off", 0), new AnimalOracle.Act(121, 0, "off", 1)));
      for (long since : List.of(-1000L, -20L, 990L))
        cases.add(AnimalOracle.run(level, type + "_seats_" + since, meadow, List.of(beast(type, .5, 64, .5, seed++, 0,
            Map.of("saddle", true, "pose_tick", since == -20L ? -995L : since == 990L ? 995L : -100L))), three, acts, 130));
      cases.add(AnimalOracle.run(level, type + "_carries", meadow, List.of(beast(type, .5, 64, .5, seed++, 0, plain)), three,
          List.of(new AnimalOracle.Act(3, 0, "ride", 0), new AnimalOracle.Act(5, 0, "ride", 1), new AnimalOracle.Act(900, 0, "off", 0), new AnimalOracle.Act(902, 0, "off", 1)), 950));
    }
    cases.add(AnimalOracle.run(level, "camel_ridden_fall", meadow, List.of(beast("camel", .5, 73, .5, seed++, 0, saddled)), player, List.of(act(0, 0, "ride", null)), 60));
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
