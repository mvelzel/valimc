import com.google.gson.*;
import java.util.*;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.ai.attributes.Attributes;
import net.minecraft.world.entity.animal.camel.Camel;
import net.minecraft.world.entity.animal.equine.*;
import net.minecraft.world.phys.Vec3;

/** Horses and llamas (VMC-046c1) for AnimalOracle: their own data and the scenes they play. */
public class EquineOracle {
  static final List<String> TYPES = List.of("minecraft:horse", "minecraft:donkey", "minecraft:mule", "minecraft:skeleton_horse",
      "minecraft:zombie_horse", "minecraft:llama", "minecraft:trader_llama");
  static final Map<String, net.minecraft.core.Holder<net.minecraft.world.entity.ai.attributes.Attribute>> BASES = Map.of(
      "health_base", Attributes.MAX_HEALTH, "jump_base", Attributes.JUMP_STRENGTH, "speed_base", Attributes.MOVEMENT_SPEED);

  static Object call(Class<?> c, Object on, String name, Class<?> type, Object value) throws Exception {
    var m = c.getDeclaredMethod(name, type); m.setAccessible(true); return m.invoke(on, value);
  }

  static void setup(AbstractHorse h, Map<String, Object> data) throws Exception {
    // What the others may depend on first: a llama's strength, a base's health.
    for (var e : BASES.entrySet()) if (data.get(e.getKey()) instanceof Double d) h.getAttribute(e.getValue()).setBaseValue(d);
    for (var e : data.entrySet()) switch (e.getKey()) {
      case "health_base", "jump_base", "speed_base" -> {}
      case "health" -> h.setHealth((Float)e.getValue());
      case "no_ai" -> h.setNoAi((Boolean)e.getValue());
      case "tame" -> h.setTamed((Boolean)e.getValue());
      case "temper" -> h.setTemper((Integer)e.getValue());
      case "saddle" -> h.setItemSlot(EquipmentSlot.SADDLE, new net.minecraft.world.item.ItemStack(net.minecraft.world.item.Items.SADDLE));
      case "body" -> h.setItemSlot(EquipmentSlot.BODY, stack((String)e.getValue(), 1));
      case "chest", "items" -> {}
      case "pose_tick" -> { var tick = ((Number)e.getValue()).longValue(); ((Camel)h).resetLastPoseChangeTick(tick); if (tick < 0) h.setPose(Pose.SITTING); }
      case "trap" -> ((SkeletonHorse)h).setTrap((Boolean)e.getValue());
      case "strength" -> call(Llama.class, h, "setStrength", int.class, e.getValue());
      case "variant" -> {
        if (h instanceof Horse) call(Horse.class, h, "setTypeVariant", int.class, e.getValue());
        else call(Llama.class, h, "setVariant", Llama.Variant.class, Llama.Variant.byId((Integer)e.getValue()));
      }
      default -> throw new IllegalArgumentException(e.getKey());
    }
    // Its chest last, as large as it is strong.
    if (data.get("chest") instanceof Boolean chest) {
      ((AbstractChestedHorse)h).setChest(chest);
      var create = AbstractHorse.class.getDeclaredMethod("createInventory"); create.setAccessible(true); create.invoke(h);
      if (data.get("items") instanceof List<?> items) for (int i = 0; i < items.size(); i++)
        if (items.get(i) instanceof String item) inventory(h).setItem(i, stack(item, 1 + i));
    }
  }

  static net.minecraft.world.item.ItemStack stack(String item, int count) {
    var stack = new net.minecraft.world.item.ItemStack(net.minecraft.core.registries.BuiltInRegistries.ITEM.getValue(net.minecraft.resources.Identifier.withDefaultNamespace(item)));
    stack.setCount(Math.min(count, stack.getMaxStackSize()));
    return stack;
  }

  static net.minecraft.world.SimpleContainer inventory(AbstractHorse h) throws ReflectiveOperationException {
    var field = AbstractHorse.class.getDeclaredField("inventory"); field.setAccessible(true);
    return (net.minecraft.world.SimpleContainer)field.get(h);
  }

  /** Its own data as a trace shows it. */
  static void data(AbstractHorse h, JsonObject o) {
    o.addProperty("tame", h.isTamed()); o.addProperty("temper", h.getTemper()); o.addProperty("bred", h.isBred());
    o.addProperty("owner", h.getOwnerReference() == null ? null : h.getOwnerReference().getUUID().getLeastSignificantBits());
    o.addProperty("saddle", h.isSaddled()); o.add("body", AnimalOracle.held(h.getItemBySlot(EquipmentSlot.BODY)));
    o.addProperty("eating", h.isEating()); o.addProperty("standing", h.isStanding());
    try {
      var flag = AbstractHorse.class.getDeclaredMethod("getFlag", int.class); flag.setAccessible(true);
      o.addProperty("mouth", (Boolean)flag.invoke(h, 64));
      if (h instanceof Horse) {
        var type = Horse.class.getDeclaredMethod("getTypeVariant"); type.setAccessible(true);
        o.addProperty("variant", (Integer)type.invoke(h));
      }
      if (h instanceof AbstractChestedHorse c) {
        var items = new JsonArray(); var inventory = inventory(h);
        for (int i = 0; i < inventory.getContainerSize(); i++) items.add(AnimalOracle.held(inventory.getItem(i)));
        o.add("items", items);
      }
    } catch (ReflectiveOperationException ex) { throw new RuntimeException(ex); }
    if (h instanceof Llama l) { o.addProperty("variant", l.getVariant().ordinal()); o.addProperty("strength", l.getStrength()); }
    if (h instanceof AbstractChestedHorse c) o.addProperty("chest", c.hasChest());
    if (h instanceof SkeletonHorse s) o.addProperty("trap", s.isTrap());
    if (h instanceof Camel c) MountOracle.camel(c, o);
    for (var e : BASES.entrySet()) o.addProperty(e.getKey(), MobAiOracle.bits(h.getAttributeBaseValue(e.getValue())));
  }

  /** What a breeding varies: tame parents of any look, strength and attributes. */
  static Map<String, Object> parent(String type, Random pick) {
    var d = new HashMap<String, Object>();
    d.put("tame", true); d.put("temper", pick.nextInt(30));
    if (type.equals("minecraft:horse")) d.put("variant", pick.nextInt(7) | pick.nextInt(5) << 8);
    if (type.endsWith("llama")) { d.put("variant", pick.nextInt(4)); d.put("strength", 1 + pick.nextInt(5)); }
    // Some past the bounds a foal's stay within, as commands set them.
    d.put("health_base", 13.0 + pick.nextInt(20)); d.put("jump_base", 0.35 + pick.nextDouble() * 0.7);
    d.put("speed_base", 0.1 + pick.nextDouble() * 0.27);
    return d;
  }

  static AnimalOracle.Beast beast(String type, double x, double z, long seed, int age, Map<String, Object> data) {
    return new AnimalOracle.Beast("minecraft:" + type, new Vec3(x, 64, z), 0, seed, age, data);
  }

  static void scenes(AnimalOracle.Farm level, List<MobAiOracle.Block> meadow, List<MobAiOracle.Stand> creative, JsonArray cases) throws Exception {
    var none = Map.<String, Object>of();
    var still = Map.<String, Object>of("no_ai", true);
    var leads = List.<AnimalOracle.Lead>of();
    // Each wanders, grazes, rears and swishes past a creative player; a foal
    // follows its parent.
    int seed = 200;
    for (var type : List.of("horse", "donkey", "mule", "skeleton_horse", "zombie_horse", "llama", "trader_llama"))
      cases.add(AnimalOracle.run(level, type + "_wander", meadow, List.of(beast(type, .5, .5, seed++, 0, none),
          beast(type, -4.5, 2.5, seed++, -2000, none)), creative, List.of(), type.equals("horse") ? 1500 : 700));
    // Over planks, snow and path its steps sound of them.
    var paved = new ArrayList<MobAiOracle.Block>();
    for (var b : meadow) paved.add(new MobAiOracle.Block(b.x(), b.y(), b.z(), b.x() < 0
        ? net.minecraft.world.level.block.Blocks.OAK_PLANKS.defaultBlockState() : b.state()));
    for (int z = 1; z < 8; z++) for (int x = 1; x < 8; x++) paved.add(new MobAiOracle.Block(x, 64, z, net.minecraft.world.level.block.Blocks.SNOW.defaultBlockState()));
    cases.add(AnimalOracle.run(level, "horse_paved", paved, List.of(beast("horse", .5, .5, 220L, 0, none)), creative, List.of(), 600));
    // Held food draws it; what a hand feeds heals it, ages a foal, betters a
    // wild one's temper and makes a tame one fall in love; anything else
    // makes a wild one mad.
    for (var food : List.of("golden_carrot", "apple"))
      cases.add(AnimalOracle.run(level, "horse_tempt_" + food, meadow, List.of(beast("horse", .5, .5, 221L, 0, none)),
          List.of(new MobAiOracle.Stand(new Vec3(6.5, 64, -3.5), "survival", "minecraft:" + food)), List.of(), 300));
    int n = 0;
    for (var food : List.of("wheat", "sugar", "hay_block", "apple", "red_mushroom", "carrot", "golden_carrot", "golden_apple", "enchanted_golden_apple", "stick")) {
      var hands = new ArrayList<AnimalOracle.Act>();
      for (int i = 0; i < 4; i++) for (int m = 0; m < 3; m++) hands.add(new AnimalOracle.Act(5 + i * 45, m, "hand", 0));
      // A tame adult's hand without food would mount it: it only eats here.
      if (!new net.minecraft.world.item.ItemStack(net.minecraft.core.registries.BuiltInRegistries.ITEM.getValue(net.minecraft.resources.Identifier.withDefaultNamespace(food))).is(net.minecraft.tags.ItemTags.HORSE_FOOD)) hands.removeIf(a -> a.mob() == 1);
      cases.add(AnimalOracle.run(level, "horse_fed_" + food, meadow, List.of(
          beast("horse", .5, .5, 222L + n, 0, Map.of("health", 40.0F)),
          beast("horse", 3.5, .5, 232L + n, 0, Map.of("tame", true, "health", 20.0F)),
          beast("donkey", .5, 3.5, 242L + n, -6000, Map.of("health", 50.0F))),
          List.of(new MobAiOracle.Stand(new Vec3(3.5, 64, 3.5), "creative", "minecraft:" + food)), hands, 200));
      if (n < 3 || food.equals("stick")) cases.add(AnimalOracle.run(level, "llama_fed_" + food, meadow, List.of(
          beast("llama", .5, .5, 252L + n, 0, Map.of("health", 30.0F, "strength", 3)),
          // Sugar feeds no llama either.
          beast("llama", 3.5, .5, 262L + n, 0, Map.of("tame", !food.equals("stick") && !food.equals("sugar"), "health", 50.0F, "strength", 2)),
          beast("llama", .5, 3.5, 272L + n, -6000, Map.of("strength", 1))),
          List.of(new MobAiOracle.Stand(new Vec3(3.5, 64, 3.5), "creative", "minecraft:" + food)), hands, 200));
      n++;
    }
    // Struck: a horse rears or panics, a llama spits back once.
    var survivor = List.of(new MobAiOracle.Stand(new Vec3(4.5, 64, 4.5), "survival", null));
    var hits = List.of(new AnimalOracle.Act(20, 0, "hit", 0, 1.0F), new AnimalOracle.Act(80, 0, "hit", 0, 2.0F), new AnimalOracle.Act(160, 0, "hit", 0, 1.0F));
    for (var type : List.of("horse", "mule", "skeleton_horse", "llama", "trader_llama"))
      cases.add(AnimalOracle.run(level, type + "_struck", meadow, List.of(beast(type, .5, .5, 280L, 0, none)), survivor, hits, 300));
    // A llama turns on a wild wolf, a trader's on zombies and illagers.
    cases.add(AnimalOracle.run(level, "llama_wolf", meadow, List.of(beast("llama", .5, .5, 281L, 0, Map.of("strength", 3)),
        beast("wolf", 5.5, 3.5, 282L, 0, still)), creative, List.of(), 300));
    cases.add(AnimalOracle.run(level, "trader_llama_zombie", meadow, List.of(beast("trader_llama", .5, .5, 283L, 0, Map.of("strength", 3)),
        beast("zombie", 5.5, 3.5, 284L, 0, still)), creative, List.of(), 300));
    // Two tame ones in love breed: a horse and a donkey a mule.
    for (var pair : List.of(List.of("horse", "horse"), List.of("horse", "donkey"), List.of("llama", "llama"))) {
      var looks = new Random(41L);
      cases.add(AnimalOracle.run(level, pair.get(0) + "_" + pair.get(1) + "_breed", meadow, List.of(
          beast(pair.get(0), .5, .5, 285L, 0, whole(parent("minecraft:" + pair.get(0), looks))),
          beast(pair.get(1), 5.5, 3.5, 286L, 0, whole(parent("minecraft:" + pair.get(1), looks)))), creative,
          List.of(new AnimalOracle.Act(0, 0, "love"), new AnimalOracle.Act(0, 1, "love")), 250));
    }
    // A led llama draws a caravan after it; a led horse follows.
    var leader = List.of(new MobAiOracle.Stand(new Vec3(2.5, 64, .5), "survival", null));
    var walks = List.of(new AnimalOracle.Walk(0, 60, 110, new Vec3(0.15, 0, 0)), new AnimalOracle.Walk(0, 200, 280, new Vec3(-0.15, 0, 0.02)));
    cases.add(AnimalOracle.run(level, "llama_caravan", meadow, List.of(beast("llama", .5, .5, 287L, 0, none),
        beast("llama", -3.5, 2.5, 288L, 0, none), beast("trader_llama", -5.5, -2.5, 289L, 0, none), beast("llama", 4.5, -5.5, 290L, 0, none)),
        leader, List.of(), List.of(new AnimalOracle.Lead(0, 0, null)), walks, 500));
    cases.add(AnimalOracle.run(level, "horse_led", meadow, List.of(beast("horse", .5, .5, 291L, 0, none)), leader, List.of(),
        List.of(new AnimalOracle.Lead(0, 0, null)), walks, 400));
    // Water: a horse floats, a skeleton horse sinks and walks on.
    var pond = new ArrayList<MobAiOracle.Block>();
    for (var b : meadow) if (Math.abs(b.x()) > 4 || Math.abs(b.z()) > 4) pond.add(b);
    for (int x = -4; x <= 4; x++) for (int z = -4; z <= 4; z++) {
      for (int y = 61; y <= 63; y++) pond.add(new MobAiOracle.Block(x, y, z, net.minecraft.world.level.block.Blocks.WATER.defaultBlockState()));
      pond.add(new MobAiOracle.Block(x, 60, z, net.minecraft.world.level.block.Blocks.STONE.defaultBlockState()));
    }
    for (var type : List.of("horse", "skeleton_horse"))
      cases.add(AnimalOracle.run(level, type + "_pond", pond, List.of(beast(type, .5, .5, 292L, 0, none)), creative, List.of(), 400));
    // Falls: heard past a block, a llama hurt from six.
    cases.add(AnimalOracle.run(level, "equine_falls", meadow, List.of(
        new AnimalOracle.Beast("minecraft:horse", new Vec3(.5, 72, .5), 0, 293L), new AnimalOracle.Beast("minecraft:horse", new Vec3(4.5, 66, .5), 0, 294L),
        new AnimalOracle.Beast("minecraft:donkey", new Vec3(-4.5, 65.5, 4.5), 0, 295L, -2000, none),
        new AnimalOracle.Beast("minecraft:llama", new Vec3(-4.5, 69, .5), 0, 296L), new AnimalOracle.Beast("minecraft:llama", new Vec3(.5, 73, 5.5), 0, 297L)),
        creative, List.of(), 80));
    ridden(level, meadow, cases);
    geared(level, meadow, cases);
    led(level, meadow, creative, cases);
  }

  /** A trader's llamas and the skeleton trap (VMC-046c4). */
  static void led(AnimalOracle.Farm level, List<MobAiOracle.Block> meadow, List<MobAiOracle.Stand> creative, JsonArray cases) throws Exception {
    var none = Map.<String, Object>of();
    // A trader that stands still leads two; nobody rides them, though the hand
    // that tries is used, and what hurts the trader they turn on.
    var near = List.of(new MobAiOracle.Stand(new Vec3(3.5, 64, 3.5), "survival", null));
    var both = List.of(new AnimalOracle.Lead(1, -1, null, 0), new AnimalOracle.Lead(2, -1, null, 0));
    var tries = List.of(new AnimalOracle.Act(40, 1, "ride", 0), new AnimalOracle.Act(60, 2, "ride", 0),
        new AnimalOracle.Act(200, 0, "strike", 3, 1.0F), new AnimalOracle.Act(300, 0, "strike", 3, 1.0F));
    cases.add(AnimalOracle.run(level, "trader_llamas_led", meadow, List.of(beast("wandering_trader", .5, .5, 500L, 0, Map.of("despawn_delay", 48000)),
        beast("trader_llama", 3.5, .5, 501L, 0, Map.of("strength", 3)), beast("trader_llama", -6.5, 2.5, 502L, 0, Map.of("tame", true)),
        beast("skeleton", 5.5, -4.5, 503L, 0, Map.of("no_ai", true))), near, tries, both, List.of(), 400));
    // With the trader they go, but a tame one.
    cases.add(AnimalOracle.run(level, "trader_llamas_leave", meadow, List.of(beast("wandering_trader", .5, .5, 504L, 0, Map.of("despawn_delay", 60)),
        beast("trader_llama", 3.5, .5, 505L, 0, none), beast("trader_llama", -6.5, 2.5, 506L, 0, Map.of("tame", true))),
        creative, List.of(), both, List.of(), 100));
    // Someone comes near a trap, which waits for more than a spectator.
    var walk = List.of(new AnimalOracle.Walk(1, 40, 140, new Vec3(-0.1, 0, 0)));
    var trap = List.of(new MobAiOracle.Stand(new Vec3(2.5, 64, 3.5), "spectator", null), new MobAiOracle.Stand(new Vec3(16.5, 64, 2.5), "creative", null));
    for (long seed = 507; seed < 511; seed++)
      cases.add(AnimalOracle.run(level, "skeleton_trap_" + seed, meadow, List.of(beast("skeleton_horse", .5, .5, seed, 0, Map.of("trap", true))),
          trap, List.of(), List.of(), walk, 200));
  }

  /** What hands put on them and take off (VMC-046c3). */
  static void geared(AnimalOracle.Farm level, List<MobAiOracle.Block> meadow, JsonArray cases) throws Exception {
    var player = new MobAiOracle.Stand(new Vec3(3.5, 64, 3.5), "survival", null);
    var things = Arrays.asList("saddle", "saddle", "iron_horse_armor", "diamond_horse_armor", "white_carpet", "red_carpet", "chest", "chest",
        "stick", null, "shears", "-shears", "shears", "shears", "shears", "chest", "leather_horse_armor", "blue_carpet", "saddle", "-shears", "-");
    int seed = 400;
    // A tame, a wild and a young one, each given one thing after another, the
    // young one's giver sneaking at times.
    for (var type : TYPES) for (int m = 0; m < 3; m++) {
      var name = type.substring(10); var acts = new ArrayList<AnimalOracle.Act>();
      for (int i = 0; i < things.size(); i++) {
        var thing = things.get(i); boolean sneak = thing != null && thing.startsWith("-") || i % 3 == 2 && m == 2;
        if (thing != null && thing.startsWith("-")) thing = thing.length() == 1 ? null : thing.substring(1);
        acts.add(new AnimalOracle.Act(5 + i * 6 + m, 0, "use", 0, sneak ? 1 : 0, thing == null ? null : "minecraft:" + thing));
        acts.add(new AnimalOracle.Act(6 + i * 6 + m, 0, "off", 0));
      }
      acts.add(new AnimalOracle.Act(149, 0, "die"));
      var data = new HashMap<String, Object>();
      if (m != 1) data.put("tame", true);
      if (name.endsWith("llama")) data.put("strength", m == 1 ? 2 : 4);
      if (m == 1 && (name.endsWith("llama") || name.equals("donkey") || name.equals("mule"))) data.putAll(Map.of("chest", true, "items", List.of("dirt", "egg")));
      cases.add(AnimalOracle.run(level, name + "_geared_" + List.of("tame", "wild", "foal").get(m), meadow,
          List.of(beast(name, .5, .5, seed++, m == 2 ? -6000 : 0, data)), List.of(player), acts, 150));
    }
    // Someone on it: a saddle still goes on, nothing else, and shears take nothing off.
    for (var type : List.of("horse", "donkey", "llama")) {
      var acts = new ArrayList<AnimalOracle.Act>(); acts.add(new AnimalOracle.Act(2, 0, "ride", 1)); int t = 5;
      for (var thing : List.of("chest", "iron_horse_armor", "white_carpet", "shears", "saddle", "saddle", "shears"))
        acts.add(new AnimalOracle.Act(t += 3, 0, "use", 0, 0, "minecraft:" + thing));
      acts.add(new AnimalOracle.Act(40, 0, "off", 1)); acts.add(new AnimalOracle.Act(42, 0, "use", 0, 0, "minecraft:shears"));
      cases.add(AnimalOracle.run(level, type + "_geared_ridden", meadow, List.of(beast(type, .5, .5, seed++, 0,
          type.equals("llama") ? Map.of("tame", true, "strength", 2) : Map.of("tame", true, "body", "golden_horse_armor"))), List.of(player, player), acts, 60));
    }
    // Armour against blows: what it lets through, and that it does not wear.
    for (var armour : List.of("leather", "copper", "iron", "golden", "diamond", "netherite")) {
      var hits = new ArrayList<AnimalOracle.Act>();
      for (int i = 0; i < 4; i++) hits.add(new AnimalOracle.Act(10 + 30 * i, 0, "hit", 0, 2.5F * (i + 1)));
      cases.add(AnimalOracle.run(level, "horse_" + armour + "_armour", meadow, List.of(beast("horse", .5, .5, seed++, 0,
          Map.of("tame", true, "health_base", 60.0, "health", 60.0F, "body", armour + "_horse_armor"))), List.of(player), hits, 130));
    }
  }

  /** The way a client's horse falls (`steps` ticks of it), from standing or a jump of `up`. */
  static double fall(double[] speed) {
    double by = speed[0]; speed[0] = (speed[0] - 0.08) * (double)0.98F; return by;
  }

  /** Players on them (VMC-046c2). */
  static void ridden(AnimalOracle.Farm level, List<MobAiOracle.Block> meadow, JsonArray cases) throws Exception {
    var none = List.<AnimalOracle.Lead>of(); var still = List.<AnimalOracle.Walk>of();
    var stone = net.minecraft.world.level.block.Blocks.STONE.defaultBlockState();
    var player = List.of(new MobAiOracle.Stand(new Vec3(3.5, 64, 3.5), "survival", null));
    // A wild one runs about with its rider until it throws it off or is won.
    var on = new ArrayList<AnimalOracle.Act>();
    for (int t = 5; t < 560; t += 60) on.add(new AnimalOracle.Act(t, 0, "ride", 0));
    int seed = 300;
    for (var type : List.of("horse", "donkey", "mule", "llama", "trader_llama")) for (int temper : List.of(0, 60, 100)) {
      var data = new HashMap<String, Object>(Map.of("temper", temper));
      if (type.endsWith("llama")) { data.put("temper", temper * 3 / 10); data.put("strength", 3); }
      cases.add(AnimalOracle.run(level, type + "_wild_ride_" + temper, meadow, List.of(beast(type, .5, .5, seed++, 0, data)), player, on, 600));
    }
    // Nobody rides these wild, nor a foal.
    cases.add(AnimalOracle.run(level, "equine_no_ride", meadow, List.of(beast("skeleton_horse", .5, .5, 320L, 0, Map.of()),
        beast("zombie_horse", 4.5, .5, 321L, 0, Map.of()), beast("horse", -4.5, .5, 322L, -3000, Map.of("tame", true))), player,
        List.of(new AnimalOracle.Act(5, 0, "ride", 0), new AnimalOracle.Act(10, 1, "ride", 0), new AnimalOracle.Act(15, 2, "ride", 0)), 60));
    // A tame one without a saddle stays its own master, and a fall is its rider's too.
    cases.add(AnimalOracle.run(level, "horse_bareback", meadow, List.of(beast("horse", .5, .5, 323L, 0, Map.of("tame", true))), player,
        List.of(new AnimalOracle.Act(5, 0, "ride", 0), new AnimalOracle.Act(250, 0, "off", 0)), 300));
    cases.add(AnimalOracle.run(level, "ridden_falls", meadow, List.of(
        new AnimalOracle.Beast("minecraft:horse", new Vec3(.5, 77, .5), 0, 324L, 0, Map.of("tame", true)),
        new AnimalOracle.Beast("minecraft:llama", new Vec3(-6.5, 69, .5), 0, 325L, 0, Map.of("tame", true)),
        new AnimalOracle.Beast("minecraft:donkey", new Vec3(6.5, 66, .5), 0, 326L, 0, Map.of("tame", true))),
        List.of(player.get(0), player.get(0), player.get(0)),
        List.of(new AnimalOracle.Act(1, 0, "ride", 0), new AnimalOracle.Act(1, 1, "ride", 1), new AnimalOracle.Act(1, 2, "ride", 2)), 60));
    // Saddled, its client moves it: along the ground at a gallop, up a step,
    // off a ledge, a jump, standing still, and off on its left or right.
    var yard = new ArrayList<>(meadow);
    for (int z = -2; z <= 3; z++) for (int x = 6; x <= 9; x++) for (int y = 64; y <= (x < 8 ? 64 : 65); y++) yard.add(new MobAiOracle.Block(x, y, z, stone));
    for (var type : List.of("horse", "donkey", "mule", "skeleton_horse", "zombie_horse")) {
      var acts = new ArrayList<AnimalOracle.Act>(); var drives = new ArrayList<AnimalOracle.Drive>();
      acts.add(new AnimalOracle.Act(5, 0, "ride", 0));
      double x = -12.5, y = 64; double[] speed = {0};
      for (int t = 10; t < 110; t++) {
        double to = x + (t < 90 ? 0.32 : 0), under = to + .7 < 6 || to - .7 > 10 ? 64 : to + .7 < 8 || to - .7 > 8 ? 65 : 66;
        if (to > 8.7 && to - .7 <= 10) under = 66;
        if (t == 25) { acts.add(new AnimalOracle.Act(t, 0, "jump", 0)); speed[0] = 0.62; }
        double by = under > y ? under - y : speed[0] != 0 || under < y ? fall(speed) : 0;
        boolean ground = false;
        if (y + by <= under) { by = under - y; speed[0] = 0; ground = true; }
        drives.add(new AnimalOracle.Drive(t, 0, new Vec3(to - x, by, 0), -90, t < 60 ? 20 : -30, ground));
        x = to; y += by;
      }
      for (int t = 130; t < 150; t++) drives.add(new AnimalOracle.Drive(t, 0, new Vec3(-0.1, 0, 0.2), 27, 0, true));
      acts.add(new AnimalOracle.Act(170, 0, "off", 0, type.equals("mule") ? 1 : 0));
      cases.add(AnimalOracle.run(level, type + "_driven", yard, List.of(beast(type, -12.5, .5, seed++, 0, Map.of("tame", true, "saddle", true))), player, acts, none, still, drives, 260));
    }
    // Down from high up, and through water.
    var drop = new ArrayList<AnimalOracle.Drive>(); double[] speed = {0}; double y = 78;
    for (int t = 5; y > 64; t++) { double by = Math.max(fall(speed), 64 - y); y += by; drop.add(new AnimalOracle.Drive(t, 0, new Vec3(0.1, by, 0), 0, 0, y <= 64)); }
    cases.add(AnimalOracle.run(level, "horse_driven_fall", meadow, List.of(new AnimalOracle.Beast("minecraft:horse", new Vec3(.5, 78, .5), 0, 3305L, 0, Map.of("tame", true, "saddle", true))),
        player, List.of(new AnimalOracle.Act(0, 0, "ride", 0)), none, still, drop, 100));
    var pond = new ArrayList<MobAiOracle.Block>();
    for (var b : meadow) if (Math.abs(b.x()) > 4 || Math.abs(b.z()) > 4) pond.add(b);
    for (int x = -4; x <= 4; x++) for (int z = -4; z <= 4; z++) {
      for (int h = 61; h <= 63; h++) pond.add(new MobAiOracle.Block(x, h, z, net.minecraft.world.level.block.Blocks.WATER.defaultBlockState()));
      pond.add(new MobAiOracle.Block(x, 60, z, stone));
    }
    for (var type : List.of("horse", "skeleton_horse")) {
      var wade = new ArrayList<AnimalOracle.Drive>(); double d = 64;
      for (int t = 5; t < 80; t++) { double by = d > 61 ? Math.max(-0.15, 61 - d) : 0; d += by; wade.add(new AnimalOracle.Drive(t, 0, new Vec3(0, by, t < 40 ? 0.05 : -0.05), 0, 0, d <= 61)); }
      cases.add(AnimalOracle.run(level, type + "_driven_pond", pond, List.of(beast(type, .5, .5, 331L, 0, Map.of("tame", true, "saddle", true))),
          player, List.of(new AnimalOracle.Act(0, 0, "ride", 0)), none, still, wade, 160));
    }
    // Without a saddle: a horse and a donkey keep it above water, a llama swims.
    int left = 332;
    for (var type : List.of("horse", "donkey", "llama", "skeleton_horse"))
      cases.add(AnimalOracle.run(level, type + "_ridden_pond", pond, List.of(beast(type, .5, .5, left++, 0, Map.of("tame", true))),
          player, List.of(new AnimalOracle.Act(0, 0, "ride", 0)), 250));
    // Where one gets off: beside it, on the other side of what is in the
    // way, up a step, down one, under a low roof, or on top of it.
    var stalls = new ArrayList<>(meadow); var beasts = new ArrayList<AnimalOracle.Beast>(); var acts = new ArrayList<AnimalOracle.Act>();
    var tame = Map.<String, Object>of("tame", true, "no_ai", true);
    var pick = new Random(99L);
    for (int i = 0; i < 12; i++) {
      int cx = -12 + i % 4 * 8, cz = -10 + i / 4 * 9;
      for (int dx = -2; dx <= 2; dx++) for (int dz = -2; dz <= 2; dz++) if (dx != 0 && Math.abs(dx) + Math.abs(dz) > 1 || Math.abs(dz) > 1) {
        // Nothing at its eyes, where it would suffocate.
        boolean near = Math.abs(dx) < 2 && Math.abs(dz) < 2;
        int kind = pick.nextInt(i < 6 ? 5 : 3);
        for (int h = 64; h < 64 + Math.min(kind, near ? 1 : 2); h++) if (i > 0) stalls.add(new MobAiOracle.Block(cx + dx, h, cz + dz, stone));
        if (kind == 3 && !near) stalls.add(new MobAiOracle.Block(cx + dx, 65, cz + dz, stone));
        if (kind == 4) stalls.add(new MobAiOracle.Block(cx + dx, 64, cz + dz, net.minecraft.world.level.block.Blocks.OAK_FENCE.defaultBlockState()));
      }
      beasts.add(new AnimalOracle.Beast("minecraft:" + List.of("horse", "donkey", "llama").get(i % 3), new Vec3(cx + .5, 64, cz + .5), 45 * i + 7, 340L + i, 0, tame));
      for (int side = 0; side < 2; side++) { acts.add(new AnimalOracle.Act(2 + i * 4 + side * 2, i, "ride", 0)); acts.add(new AnimalOracle.Act(3 + i * 4 + side * 2, i, "off", 0, side)); }
    }
    cases.add(AnimalOracle.run(level, "equine_dismounts", stalls, beasts, player, acts, 60));
  }

  // Its own health is its maximum: only a whole one breeds.
  static Map<String, Object> whole(Map<String, Object> data) {
    data.put("health", ((Double)data.get("health_base")).floatValue()); return data;
  }
}
