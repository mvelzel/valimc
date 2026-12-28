import java.util.*;
import com.google.gson.*;
import net.minecraft.core.BlockPos;
import net.minecraft.world.entity.*;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.phys.Vec3;

/**
 * Leads from mob to mob in `AnimalOracle`'s scenes (VMC-043n4), a stage of
 * their own (`mob_leads`): dogs behind horses, chains behind a player, and what
 * hangs under a happy ghast on one lead or on four.
 */
public final class LeadOracle {
  private LeadOracle() {}

  static AnimalOracle.Beast beast(String type, double x, double y, double z, long seed, int age, Map<String, Object> data) {
    return new AnimalOracle.Beast("minecraft:" + type, new Vec3(x, y, z), 0, seed, age, data);
  }

  static AnimalOracle.Beast beast(String type, double x, double y, double z, long seed) { return beast(type, x, y, z, seed, 0, Map.of()); }

  /** Mob `mob` on a lead that mob `by` holds. */
  static AnimalOracle.Lead held(int mob, int by) { return new AnimalOracle.Lead(mob, -1, null, by); }

  static AnimalOracle.Act hit(int tick, int mob, float amount) { return new AnimalOracle.Act(tick, mob, "hit", 0, amount); }

  static void scenes(AnimalOracle.Farm level, JsonArray cases) throws Exception {
    var meadow = MobAiOracle.floor(63, 12, Blocks.GRASS_BLOCK.defaultBlockState());
    // Wide enough that none reaches its edge: a path past it goes nowhere here.
    var field = MobAiOracle.floor(63, 36, Blocks.GRASS_BLOCK.defaultBlockState());
    var none = List.<AnimalOracle.Act>of(); var still = List.<AnimalOracle.Walk>of();
    var far = List.of(new MobAiOracle.Stand(new Vec3(10.5, 64, 9.5), "survival", null));
    var near = List.of(new MobAiOracle.Stand(new Vec3(2.5, 64, .5), "survival", null));
    var walks = List.of(new AnimalOracle.Walk(0, 20, 80, new Vec3(0.12, 0, 0)), new AnimalOracle.Walk(0, 80, 130, new Vec3(0, 0, 0.16)),
        new AnimalOracle.Walk(0, 200, 290, new Vec3(-0.2, 0, -0.05)));
    long seed = 1300;
    // A dog behind a horse that wanders, and that runs once it is struck; the
    // held mob ticks after its holder, or before it.
    for (int n = 0; n < 4; n++) {
      var beasts = List.of(beast("horse", .5, 64, .5, seed++), beast("wolf", -1.5, 64, 2.5, seed++));
      if (n % 2 == 1) beasts = List.of(beasts.get(1), beasts.get(0));
      int horse = n % 2;
      cases.add(AnimalOracle.run(level, "dog_behind_horse_" + n, meadow, beasts, far, n < 2 ? none : List.of(hit(40, horse, 1.0F), hit(200, horse, 1.0F), hit(320, horse, 1.0F)),
          List.of(held(1 - horse, horse)), still, 600));
    }
    // Chains of three: behind a player who walks about, and by themselves.
    for (int n = 0; n < 2; n++) {
      var leads = new ArrayList<>(List.of(held(1, 0), held(2, 1)));
      if (n == 0) leads.add(new AnimalOracle.Lead(0, 0, null));
      cases.add(AnimalOracle.run(level, n == 0 ? "chain_led" : "chain_free", field, List.of(beast("horse", .5, 64, .5, seed++), beast("cow", -2.5, 64, 1.5, seed++), beast("pig", -4.5, 64, .5, seed++)),
          near, none, leads, n == 0 ? walks : still, 500));
    }
    // Two that hold each other.
    cases.add(AnimalOracle.run(level, "each_other", meadow, List.of(beast("cow", .5, 64, .5, seed++), beast("sheep", 3.5, 64, 2.5, seed++, 0, Map.of("color", 3))),
        far, none, List.of(held(0, 1), held(1, 0)), still, 300));
    // Under a happy ghast: what hangs on one lead, and on four.
    for (var type : List.of("cow", "llama", "horse", "camel", "donkey")) for (int n = 0; n < 2; n++) {
      var beasts = List.of(beast("happy_ghast", .5, n == 0 ? 68 : 73, .5, seed++), beast(type, 1.5, 64, -1.5, seed++));
      if (n == 1) beasts = List.of(beasts.get(1), beasts.get(0));
      cases.add(AnimalOracle.run(level, type + "_under_ghast_" + n, field, beasts, far, none, List.of(held(1 - n, n)), still, 500));
    }
    // Four of them at once.
    cases.add(AnimalOracle.run(level, "four_under_ghast", field, List.of(beast("happy_ghast", .5, 70, .5, seed++), beast("horse", 3.5, 64, .5, seed++), beast("mule", -3.5, 64, .5, seed++),
        beast("camel", .5, 64, 4.5, seed++), beast("sheep", .5, 64, -3.5, seed++, 0, Map.of("color", 5))), far, none, List.of(held(1, 0), held(2, 0), held(3, 0), held(4, 0)), still, 500));
    // A ghast on a lead that a cow holds, with a horse on its own; led by a player.
    cases.add(AnimalOracle.run(level, "ghast_led", field, List.of(beast("cow", .5, 64, .5, seed++), beast("happy_ghast", 1.5, 70, .5, seed++), beast("horse", 2.5, 64, 3.5, seed++)),
        near, none, List.of(new AnimalOracle.Lead(0, 0, null), held(1, 0), held(2, 1)), walks, 500));
    // Its rider flies it off with a horse under it.
    var acts = new ArrayList<AnimalOracle.Act>(); var drives = new ArrayList<AnimalOracle.Drive>();
    acts.add(new AnimalOracle.Act(20, 0, "ride", 0));
    for (int t = 32; t < 150; t++) drives.add(new AnimalOracle.Drive(t, 0, new Vec3(t < 100 ? 0.05 : 0, 0.05, t < 100 ? 0 : 0.05), t < 100 ? -90 : 0, -20, false));
    acts.add(new AnimalOracle.Act(170, 0, "off", 0));
    cases.add(AnimalOracle.run(level, "ghast_flown", field, List.of(beast("happy_ghast", .5, 66, .5, seed++, 0, Map.of("worn", "minecraft:white_harness")), beast("horse", 1.5, 64, -3.5, seed++)),
        List.of(new MobAiOracle.Stand(new Vec3(3.5, 64, 6.5), "survival", null)), acts, List.of(held(1, 0)), still, drives, 260));
    // A lead that is too long from the start breaks at its holder, a ghast's later than others'.
    cases.add(AnimalOracle.run(level, "ghast_too_high", field, List.of(beast("happy_ghast", .5, 78, .5, seed++), beast("horse", 1.5, 64, .5, seed++), beast("cow", -5.5, 64, -5.5, seed++), beast("happy_ghast", -5.5, 75, -5.5, seed++)),
        far, none, List.of(held(1, 0), held(3, 2)), still, 100));
    // One that thinks of nothing holds, and hangs.
    cases.add(AnimalOracle.run(level, "still_holder", meadow, List.of(beast("cow", .5, 64, .5, seed++, 0, Map.of("no_ai", true)), beast("pig", 7.5, 64, .5, seed++), beast("sheep", -7.5, 64, 2.5, seed++, 0, Map.of("no_ai", true, "color", 1))),
        far, List.of(hit(100, 1, 1.0F)), List.of(held(1, 0), held(2, 0)), still, 300));
    // The holder dies, or the one it holds: the lead falls where that one stands.
    for (int n = 0; n < 2; n++)
      cases.add(AnimalOracle.run(level, n == 0 ? "holder_dies" : "held_dies", meadow, List.of(beast("cow", .5, 64, .5, seed++), beast("pig", 4.5, 64, .5, seed++)),
          far, List.of(hit(60, n, 100.0F)), List.of(held(1, 0)), still, 90));
  }

  public static void main(String[] args) throws Exception {
    var level = AnimalOracle.farm(AnimalOracle.boot());
    var cases = new JsonArray();
    scenes(level, cases);
    var out = new JsonObject(); out.addProperty("version", Pin.VERSION); out.add("cases", cases);
    for (var other : List.of("breeding", "spawns", "drops")) out.add(other, new JsonArray());
    java.nio.file.Files.writeString(java.nio.file.Path.of(args[0]), new GsonBuilder().disableHtmlEscaping().serializeNulls().create().toJson(out));
    System.out.println("PASS: " + cases.size() + " vanilla scenes of leads from mob to mob.");
  }
}
