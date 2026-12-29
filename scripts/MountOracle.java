import java.util.*;
import com.google.gson.*;
import net.minecraft.core.BlockPos;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.animal.happyghast.HappyGhast;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.phys.Vec3;

/**
 * The mounts that are not horses in `AnimalOracle`'s scenes (VMC-046d), a stage
 * of their own (`mounts`): pigs and striders under a saddle, steered and spurred
 * on with a stick, camels, nautiluses, and happy ghasts.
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

  /** Whether `m` thinks with a brain, whose sensors want a server's players. */
  static boolean thinks(Mob m) {
    return m instanceof net.minecraft.world.entity.animal.camel.Camel || m instanceof net.minecraft.world.entity.animal.nautilus.AbstractNautilus || m instanceof HappyGhast;
  }

  /**
   * Whether `item` would bring a grown tame nautilus or a ridden horse in love, which only a server's own
   * player does.
   */
  static boolean sated(Mob m, String item) {
    if (item == null || !(m instanceof net.minecraft.world.entity.animal.Animal a) || a.isBaby()
        || !a.isFood(new net.minecraft.world.item.ItemStack(net.minecraft.core.registries.BuiltInRegistries.ITEM.getValue(net.minecraft.resources.Identifier.parse(item))))) return false;
    return a instanceof net.minecraft.world.entity.animal.nautilus.AbstractNautilus n && n.isTame() && n.getHealth() >= n.getMaxHealth()
        || a instanceof net.minecraft.world.entity.animal.equine.AbstractHorse && a.isVehicle();
  }

  /** A nautilus's own (VMC-046d3): a tamable's, its dash and its wait for the next, its variant, its home and gear. */
  static void nautilus(net.minecraft.world.entity.animal.nautilus.AbstractNautilus n, JsonObject o) {
    AnimalOracle.tamable(o, n);
    o.addProperty("dash", n.isDashing()); o.addProperty("air", n.getAirSupply());
    if (n instanceof net.minecraft.world.entity.animal.nautilus.ZombieNautilus z) o.addProperty("variant", z.getVariant().unwrapKey().orElseThrow().identifier().toString());
    o.addProperty("saddle", n.isSaddled()); o.add("worn", AnimalOracle.held(n.getBodyArmorItem()));
    if (n.hasHome()) { var h = AnimalOracle.at(n.getHomePosition()); h.add(n.getHomeRadius()); o.add("home", h); } else o.add("home", JsonNull.INSTANCE);
  }

  /** A happy ghast's own (VMC-046d4): how long it holds still, its air, its harness and its home. */
  static void ghast(HappyGhast g, JsonObject o) {
    try { o.addProperty("still_timeout", MobAiOracle.field(HappyGhast.class, "serverStillTimeout").getInt(g)); }
    catch (Exception e) { throw new RuntimeException(e); }
    if (g.staysStill() != o.get("still_timeout").getAsInt() > 0) throw new AssertionError("Its flag lags");
    o.addProperty("air", g.getAirSupply()); o.add("worn", AnimalOracle.held(g.getBodyArmorItem()));
    if (g.hasHome()) { var h = AnimalOracle.at(g.getHomePosition()); h.add(g.getHomeRadius()); o.add("home", h); } else o.add("home", JsonNull.INSTANCE);
  }

  /** Their own data in a trace. */
  static void data(Mob m, JsonObject o) {
    if (m instanceof HappyGhast g) ghast(g, o);
    if (m instanceof net.minecraft.world.entity.animal.nautilus.AbstractNautilus n) nautilus(n, o);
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
    nautiluses(level, meadow, cases);
    ghasts(level, meadow, cases);
  }

  public static void main(String[] args) throws Exception {
    var level = AnimalOracle.farm(AnimalOracle.boot());
    var cases = new JsonArray();
    scenes(level, MobAiOracle.floor(63, 12, Blocks.GRASS_BLOCK.defaultBlockState()), cases);
    var out = new JsonObject(); out.addProperty("version", Pin.VERSION); out.add("cases", cases);
    for (var other : List.of("breeding", "spawns", "drops")) out.add(other, new JsonArray());
    java.nio.file.Files.writeString(java.nio.file.Path.of(args[0]), new GsonBuilder().disableHtmlEscaping().serializeNulls().create().toJson(out));
    System.out.println("PASS: " + cases.size() + " vanilla scenes of mounts.");
  }

  /** Happy ghasts and ghastlings (VMC-046d4). */
  static void ghasts(AnimalOracle.Farm level, List<MobAiOracle.Block> meadow, JsonArray cases) throws Exception {
    var none = List.<AnimalOracle.Lead>of(); var still = List.<AnimalOracle.Walk>of(); var plain = Map.<String, Object>of();
    var type = "happy_ghast";
    var worn = Map.<String, Object>of("worn", "minecraft:white_harness");
    var stone = Blocks.STONE.defaultBlockState();
    long seed = 900;
    // Some of what it keeps clear of, and pillars.
    var garden = new ArrayList<>(meadow);
    for (int i = -10; i <= 10; i += 4) {
      garden.add(new MobAiOracle.Block(i, 64, i, Blocks.CACTUS.defaultBlockState())); garden.add(new MobAiOracle.Block(-i, 63, i, Blocks.MAGMA_BLOCK.defaultBlockState()));
      for (int y = 64; y < 72; y++) garden.add(new MobAiOracle.Block(i, y, 7, stone));
    }
    var far = List.of(new MobAiOracle.Stand(new Vec3(10.5, 64, 4.5), "creative", null));
    // They drift about, a ghastling after whom it sees.
    for (int n = 0; n < 4; n++)
      cases.add(AnimalOracle.run(level, type + "_idle_" + n, n % 2 == 0 ? meadow : garden, List.of(beast(type, .5, 68, .5, seed++, 0, n < 2 ? plain : worn), beast(type, -7.5, 66, 4.5, seed++, -12000, plain)),
          n == 1 ? List.of() : far, List.of(), 1000));
    cases.add(AnimalOracle.run(level, "ghastling_alone", garden, List.of(beast(type, .5, 65, .5, seed++, -12000, plain)), List.of(), List.of(), 1200));
    // Snowballs draw them, and harnesses one without.
    for (var item : List.of("snowball", "red_harness"))
      cases.add(AnimalOracle.run(level, type + "_tempted_" + item, meadow, List.of(beast(type, .5, 68, .5, seed++, 0, plain), beast(type, -7.5, 68, 6.5, seed++, 0, worn), beast(type, -4.5, 65, -6.5, seed++, -6000, plain)),
          List.of(new MobAiOracle.Stand(new Vec3(9.5, 64, -5.5), "survival", "minecraft:" + item)), List.of(), 500));
    // Struck, a young one flees.
    cases.add(AnimalOracle.run(level, type + "_struck", garden, List.of(beast(type, .5, 68, .5, seed++, 0, plain), beast(type, -6.5, 66, 2.5, seed++, -9000, plain)),
        List.of(new MobAiOracle.Stand(new Vec3(3.5, 64, 3.5), "survival", null)),
        List.of(new AnimalOracle.Act(20, 0, "hit", 0, 1.0F), new AnimalOracle.Act(25, 1, "hit", 0, 2.0F), new AnimalOracle.Act(200, 1, "hit", 0, 1.0F)), 400));
    // It heals by itself.
    cases.add(AnimalOracle.run(level, type + "_heals", meadow, List.of(beast(type, .5, 68, .5, seed++, 0, Map.of("health", 5.0F)), beast(type, -7.5, 66, 4.5, seed++, -12000, Map.of("health", 19.5F))), far, List.of(), 1250));
    // What hands do with a grown and a young one, sneaking at times.
    var things = Arrays.asList("snowball", "saddle", null, "white_harness", null, "-white_harness", "red_harness", "-", "stick", "-stick", "snowball", "-shears", "golden_dandelion", "shears", null, "blue_harness", "-shears");
    for (int young = 0; young < 2; young++) {
      var acts = new ArrayList<AnimalOracle.Act>(); int t = 5;
      for (var thing : things) {
        boolean sneak = thing != null && thing.startsWith("-");
        var item = sneak ? thing.substring(1) : thing;
        acts.add(new AnimalOracle.Act(t, 0, "use", 0, sneak ? 1 : 0, item == null || item.isEmpty() ? null : "minecraft:" + item));
        acts.add(act(t + 3, 0, "off", null)); t += 6;
      }
      cases.add(AnimalOracle.run(level, (young == 0 ? type : "ghastling") + "_handled", meadow, List.of(beast(type, .5, 65, .5, seed++, young == 0 ? 0 : -6000, plain)),
          List.of(new MobAiOracle.Stand(new Vec3(3.5, 64, 3.5), "survival", null)), acts, t + 6));
    }
    // One grows up, by itself and fed.
    cases.add(AnimalOracle.run(level, "ghastling_grows", meadow, List.of(beast(type, .5, 66, .5, seed++, -100, plain), beast(type, -7.5, 66, .5, seed++, -260, plain)), far,
        List.of(new AnimalOracle.Act(150, 1, "feed")), 500));
    // Four ride it, no fifth; the first steers, and leaves it to the second.
    // For who gets off it holds still.
    var five = new ArrayList<MobAiOracle.Stand>();
    for (int i = 0; i < 5; i++) five.add(new MobAiOracle.Stand(new Vec3(i * 2 - 5.5, 64, 6.5), "survival", null));
    var acts = new ArrayList<AnimalOracle.Act>(); var drives = new ArrayList<AnimalOracle.Drive>();
    for (int i = 0; i < 5; i++) acts.add(new AnimalOracle.Act(80 + i * 2, 0, "ride", i));
    for (int t = 92; t < 180; t++) drives.add(new AnimalOracle.Drive(t, 0, new Vec3(t < 140 ? 0.06 : 0, 0.02, t < 140 ? 0 : 0.05), t < 140 ? -90 : 30, t < 140 ? 24 : -30, false));
    acts.add(new AnimalOracle.Act(190, 0, "off", 0));
    for (int t = 215; t < 240; t++) drives.add(new AnimalOracle.Drive(t, 1, new Vec3(-0.05, 0, 0), 90, -10, false));
    acts.add(new AnimalOracle.Act(250, 0, "off", 1)); acts.add(new AnimalOracle.Act(255, 0, "off", 2)); acts.add(new AnimalOracle.Act(258, 0, "ride", 0));
    acts.add(new AnimalOracle.Act(300, 0, "off", 3)); acts.add(new AnimalOracle.Act(330, 0, "off", 0));
    cases.add(AnimalOracle.run(level, type + "_ridden", meadow, List.of(beast(type, -2.5, 65, .5, seed++, 0, worn)), five, acts, none,
        // Who stands on it still walks off, or the second could not steer.
        List.of(new AnimalOracle.Walk(0, 191, 201, new Vec3(0, 0, 0.6))), drives, 450));
    // It holds still for who stands on it, or right by its edge, and turns square.
    for (int n = 0; n < 3; n++) {
      var over = List.of(new MobAiOracle.Stand(new Vec3(.5, 69, n == 2 ? 3.4 : .5), "survival", null), new MobAiOracle.Stand(new Vec3(8.5, 64, 8.5), n == 1 ? "spectator" : "survival", null));
      var on = new AnimalOracle.Beast("minecraft:" + type, new Vec3(.5, 65, .5), 30 + 70 * n, seed++, 0, worn);
      cases.add(AnimalOracle.run(level, type + "_stood_on_" + n, meadow, List.of(on), over, n == 1 ? List.of() : List.of(new AnimalOracle.Act(100, 0, "ride", 1), new AnimalOracle.Act(160, 0, "off", 1)),
          none, List.of(new AnimalOracle.Walk(0, 200, 260, new Vec3(0.1, 0, 0.1))), 400));
    }
    // On a lead, of a player who walks off and of a knot.
    var leader = List.of(new MobAiOracle.Stand(new Vec3(5.5, 64, .5), "survival", null));
    var walks = List.of(new AnimalOracle.Walk(0, 30, 100, new Vec3(0.12, 0, 0)), new AnimalOracle.Walk(0, 200, 300, new Vec3(-0.15, 0, 0.02)), new AnimalOracle.Walk(0, 400, 440, new Vec3(0.6, 0, 0)));
    for (int age : List.of(0, -12000))
      cases.add(AnimalOracle.run(level, (age == 0 ? type : "ghastling") + "_led", meadow, List.of(beast(type, .5, 67, .5, seed++, age, plain)), leader, List.of(), List.of(new AnimalOracle.Lead(0, 0, null)), walks, 500));
    var fenced = new ArrayList<>(meadow); fenced.add(new MobAiOracle.Block(3, 64, 3, Blocks.OAK_FENCE.defaultBlockState()));
    cases.add(AnimalOracle.run(level, type + "_tied", fenced, List.of(beast(type, .5, 68, .5, seed++, 0, worn), beast(type, -6.5, 66, .5, seed++, -12000, plain)), far, List.of(),
        List.of(new AnimalOracle.Lead(0, -1, new BlockPos(3, 64, 3)), new AnimalOracle.Lead(1, -1, new BlockPos(3, 64, 3))), still, 800));
    // In water a grown one rises; a young one swims, and does not drown.
    var pool = new ArrayList<MobAiOracle.Block>();
    for (var b : meadow) if (Math.abs(b.x()) > 9 || Math.abs(b.z()) > 9) pool.add(b);
    for (int x = -10; x <= 10; x++) for (int z = -10; z <= 10; z++) {
      boolean wall = Math.abs(x) > 9 || Math.abs(z) > 9;
      pool.add(new MobAiOracle.Block(x, 55, z, stone));
      for (int y = 56; y <= (wall ? 62 : 63); y++) pool.add(new MobAiOracle.Block(x, y, z, (wall ? Blocks.STONE : Blocks.WATER).defaultBlockState()));
    }
    for (int n = 0; n < 2; n++)
      cases.add(AnimalOracle.run(level, type + "_wet_" + n, pool, List.of(beast(type, .5, 57, .5, seed++, 0, plain), beast(type, -5.5, 58, 4.5, seed++, -12000, plain)), n == 0 ? far : List.of(), List.of(), 600));
    // Shut in, it seldom finds a way.
    var hall = new ArrayList<>(meadow);
    for (int x = -6; x <= 6; x++) for (int z = -6; z <= 6; z++) for (int y = 64; y <= 74; y++)
      if (Math.abs(x) == 6 || Math.abs(z) == 6 || y == 74) hall.add(new MobAiOracle.Block(x, y, z, stone));
      else if (y == 64 && x > 2) hall.add(new MobAiOracle.Block(x, y, z, Blocks.LAVA.defaultBlockState()));
    cases.add(AnimalOracle.run(level, type + "_shut_in", hall, List.of(beast(type, .5, 67, .5, seed++, 0, plain), beast(type, -3.5, 65, -3.5, seed++, -12000, plain)), List.of(), List.of(), 800));
  }

  /** Nautiluses and zombie nautiluses (VMC-046d3), most in a pool of 19 by 19 blocks, 6 deep, flush with the meadow. */
  static void nautiluses(AnimalOracle.Farm level, List<MobAiOracle.Block> meadow, JsonArray cases) throws Exception {
    var none = List.<AnimalOracle.Lead>of(); var still = List.<AnimalOracle.Walk>of(); var plain = Map.<String, Object>of();
    var pool = new ArrayList<MobAiOracle.Block>();
    for (var b : meadow) if (Math.abs(b.x()) > 9 || Math.abs(b.z()) > 9) pool.add(b);
    for (int x = -10; x <= 10; x++) for (int z = -10; z <= 10; z++) {
      boolean wall = Math.abs(x) > 9 || Math.abs(z) > 9;
      pool.add(new MobAiOracle.Block(x, 57, z, Blocks.STONE.defaultBlockState()));
      for (int y = 58; y <= (wall ? 62 : 63); y++) pool.add(new MobAiOracle.Block(x, y, z, (wall ? Blocks.STONE : Blocks.WATER).defaultBlockState()));
    }
    var ashore = List.of(new MobAiOracle.Stand(new Vec3(10.5, 64, 4.5), "creative", null));
    var swimmer = List.of(new MobAiOracle.Stand(new Vec3(3.5, 60, 3.5), "survival", null));
    var tame = Map.<String, Object>of("owner", 0);
    var saddled = Map.<String, Object>of("owner", 0, "saddle", true, "worn", "minecraft:iron_nautilus_armor");
    long seed = 800;
    for (var type : List.of("nautilus", "zombie_nautilus")) {
      boolean dead = type.startsWith("zombie");
      // They swim about, a young one after its parent; a tame one keeps near where it was left.
      for (int n = 0; n < 2; n++) {
        var beasts = new ArrayList<>(List.of(beast(type, .5, 60, .5, seed++, 0, plain), beast(type, -5.5, 59, 4.5, seed++, 0, n == 0 ? tame : saddled)));
        if (dead) beasts.add(beast(type, 4.5, 59, -3.5, seed++, 0, Map.of("variant", "minecraft:warm"))); else beasts.add(beast(type, -4.5, 60, -3.5, seed++, -12000, plain));
        cases.add(AnimalOracle.run(level, type + "_idle_" + n, pool, beasts, ashore, List.of(), 1200));
      }
      // Fish draw them.
      cases.add(AnimalOracle.run(level, type + "_tempted", pool, List.of(beast(type, .5, 60, .5, seed++, 0, plain), beast(type, -4.5, 60, 2.5, seed++, dead ? 0 : -6000, plain), beast(type, -4.5, 60, -2.5, seed++, 0, tame)),
          List.of(new MobAiOracle.Stand(new Vec3(8.5, 62, -3.5), "survival", "minecraft:cod")), List.of(), 400));
      // Now and then one goes for a pufferfish.
      for (int n = 0; n < 4; n++)
        cases.add(AnimalOracle.run(level, type + "_hunts_" + n, pool, List.of(beast(type, .5, 60, .5, seed++, 0, plain), beast(type, -5.5, 59, 4.5, seed++, 0, plain),
            beast("pufferfish", 4.5, 59, -3.5, seed++, 0, Map.of("no_ai", true))), ashore, List.of(), 300));
      // Struck in the water it charges back, but not a tame one, nor one ashore; a young one runs.
      var hits = List.of(new AnimalOracle.Act(20, 0, "hit", 0, 1.0F), new AnimalOracle.Act(25, 1, "hit", 0, 2.0F), new AnimalOracle.Act(26, 2, "hit", 0, 2.0F), new AnimalOracle.Act(250, 0, "hit", 0, 1.0F));
      for (int n = 0; n < 2; n++)
        cases.add(AnimalOracle.run(level, type + "_struck_" + n, pool, List.of(beast(type, .5, 60, .5, seed++, 0, plain), beast(type, -4.5, 60, 2.5, seed++, 0, tame), beast(type, 5.5, 59, -4.5, seed++, dead ? 0 : -9000, plain)),
            n == 0 ? swimmer : List.of(new MobAiOracle.Stand(new Vec3(10.5, 64, .5), "survival", null)), hits, 450));
      // On land it lies, and one that lives dries out.
      cases.add(AnimalOracle.run(level, type + "_ashore", meadow, List.of(beast(type, .5, 64, .5, seed++, 0, plain), beast(type, -5.5, 65, 4.5, seed++, dead ? 0 : -3000, plain)), ashore, List.of(), 380));
      // What hands do with a wild, a tame and a young one, sneaking at times.
      var things = Arrays.asList("cod", "saddle", null, "pufferfish", "pufferfish_bucket", "pufferfish", "pufferfish", "pufferfish", "pufferfish", "pufferfish", "pufferfish", "-", "saddle", "-saddle",
          "iron_nautilus_armor", "copper_nautilus_armor", "stick", null, "shears", "shears", "shears", "saddle", "golden_dandelion", "-");
      for (int kind = 0; kind < (dead ? 2 : 3); kind++) for (boolean wet : List.of(true, false)) {
        var acts = new ArrayList<AnimalOracle.Act>(); int t = 5; int k = kind;
        // Only a server's own player brings a tame one in love.
        for (var thing : things) {
          boolean sneak = thing != null && thing.startsWith("-");
          var item = sneak ? thing.substring(1) : thing;
          if (item != null && (k == 1 && (item.contains("puffer") || item.equals("cod")))) continue;
          if (k == 0 && acts.stream().filter(a -> a.what().equals("use")).count() >= 8) break;
          acts.add(new AnimalOracle.Act(t, 0, "use", 0, sneak ? 1 : 0, item == null || item.isEmpty() ? null : "minecraft:" + item));
          acts.add(act(t + 3, 0, "off", null)); t += 6;
        }
        cases.add(AnimalOracle.run(level, type + "_handled_" + List.of("wild", "tame", "young").get(kind) + (wet ? "" : "_ashore"), wet ? pool : meadow,
            List.of(beast(type, .5, wet ? 60 : 64, .5, seed++, kind == 2 ? -6000 : 0, kind == 1 ? tame : plain)), wet ? swimmer : List.of(new MobAiOracle.Stand(new Vec3(3.5, 64, 3.5), "survival", null)), acts, t + 6));
      }
      // Fish heal a tame one, by what they feed.
      cases.add(AnimalOracle.run(level, type + "_healed", pool, List.of(beast(type, .5, 60, .5, seed++, 0, Map.of("owner", 0, "health", 1.0F))), swimmer,
          List.of(act(5, 0, "use", "cod"), act(15, 0, "use", "pufferfish_bucket"), act(25, 0, "use", "cooked_cod")), 40));
      // Its rider steers it and has it dash, and leaves it; one without a saddle goes its own way.
      for (boolean wet : List.of(true, false)) {
        var acts = new ArrayList<AnimalOracle.Act>(); var drives = new ArrayList<AnimalOracle.Drive>();
        acts.add(new AnimalOracle.Act(3, 0, "ride", 0));
        for (int at : List.of(12, 14, 60, 80, 130)) acts.add(new AnimalOracle.Act(at, 0, "jump", 0));
        for (int t = 9; t < 90; t++) drives.add(new AnimalOracle.Drive(t, 0, new Vec3(t < 60 ? 0.06 : 0, wet ? (t < 60 ? -0.02 : 0.03) : 0, t < 60 ? 0 : 0.05), t < 60 ? -90 : 0, t < 60 ? 24 : -30, !wet));
        acts.add(new AnimalOracle.Act(150, 0, "off", 0));
        cases.add(AnimalOracle.run(level, type + "_ridden" + (wet ? "" : "_ashore"), wet ? pool : meadow, List.of(beast(type, -2.5, wet ? 60 : 64, .5, seed++, 0, saddled)),
            wet ? swimmer : List.of(new MobAiOracle.Stand(new Vec3(3.5, 64, 3.5), "survival", null)), acts, none, still, drives, 220));
      }
      cases.add(AnimalOracle.run(level, type + "_carries", pool, List.of(beast(type, .5, 60, .5, seed++, 0, tame)), swimmer,
          List.of(new AnimalOracle.Act(3, 0, "ride", 0), new AnimalOracle.Act(300, 0, "off", 0)), 350));
      // On a lead.
      cases.add(AnimalOracle.run(level, type + "_led", pool, List.of(beast(type, .5, 60, .5, seed++, 0, plain)), List.of(new MobAiOracle.Stand(new Vec3(10.5, 64, .5), "survival", null)), List.of(),
          List.of(new AnimalOracle.Lead(0, 0, null)), List.of(new AnimalOracle.Walk(0, 60, 100, new Vec3(0, 0, 0.12)), new AnimalOracle.Walk(0, 200, 240, new Vec3(0.03, 0, -0.1))), 300));
    }
    // Two in love: a tame one's child is its owner's.
    for (int n = 0; n < 2; n++)
      cases.add(AnimalOracle.run(level, "nautilus_breed_" + n, pool, List.of(beast("nautilus", .5, 60, .5, seed++, 0, n == 0 ? plain : tame), beast("nautilus", 5.5, 60, 3.5, seed++, 0, n == 0 ? plain : tame)), ashore,
          List.of(new AnimalOracle.Act(0, 0, "love"), new AnimalOracle.Act(0, 1, "love")), 300));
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
      // Nor is it mounted where a pack's tags leave its food out.
      if (type.equals("camel_husk") && !new net.minecraft.world.item.ItemStack(net.minecraft.world.item.Items.RABBIT_FOOT).is(net.minecraft.tags.ItemTags.CAMEL_HUSK_FOOD)) hands.clear();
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
