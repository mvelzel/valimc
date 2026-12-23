import com.google.gson.*;
import java.util.*;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.ai.attributes.Attributes;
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
      case "chest" -> ((AbstractChestedHorse)h).setChest((Boolean)e.getValue());
      case "strength" -> call(Llama.class, h, "setStrength", int.class, e.getValue());
      case "variant" -> {
        if (h instanceof Horse) call(Horse.class, h, "setTypeVariant", int.class, e.getValue());
        else call(Llama.class, h, "setVariant", Llama.Variant.class, Llama.Variant.byId((Integer)e.getValue()));
      }
      default -> throw new IllegalArgumentException(e.getKey());
    }
  }

  /** Its own data as a trace shows it. */
  static void data(AbstractHorse h, JsonObject o) {
    o.addProperty("tame", h.isTamed()); o.addProperty("temper", h.getTemper()); o.addProperty("bred", h.isBred());
    o.addProperty("eating", h.isEating()); o.addProperty("standing", h.isStanding());
    try {
      var flag = AbstractHorse.class.getDeclaredMethod("getFlag", int.class); flag.setAccessible(true);
      o.addProperty("mouth", (Boolean)flag.invoke(h, 64));
      if (h instanceof Horse) {
        var type = Horse.class.getDeclaredMethod("getTypeVariant"); type.setAccessible(true);
        o.addProperty("variant", (Integer)type.invoke(h));
      }
    } catch (ReflectiveOperationException ex) { throw new RuntimeException(ex); }
    if (h instanceof Llama l) { o.addProperty("variant", l.getVariant().ordinal()); o.addProperty("strength", l.getStrength()); }
    if (h instanceof AbstractChestedHorse c) o.addProperty("chest", c.hasChest());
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
      if (food.equals("stick") || food.equals("red_mushroom")) hands.removeIf(a -> a.mob() == 1);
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
  }

  // Its own health is its maximum: only a whole one breeds.
  static Map<String, Object> whole(Map<String, Object> data) {
    data.put("health", ((Double)data.get("health_base")).floatValue()); return data;
  }
}
