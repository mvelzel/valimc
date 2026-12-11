import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.world.entity.Entity;
import net.minecraft.world.entity.monster.Ravager;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.gamerules.GameRules;
import net.minecraft.world.phys.Vec3;

/**
 * Ravagers (VMC-044d5) ticking with their own goals, in MobAiOracle's probe
 * level and trace format (`MobAiOracle.run`), with a ravager's entity events
 * and its attack, stun and roar ticks in its rows. `cases OUT` writes the
 * traces `check_mob_ai.exs` replays.
 */
public class RavagerOracle {
  static class Probe extends MobAiOracle.Probe {
    // A ravager's events (4: its hit, 39: stunned, 69: its roar), as its row's.
    public void broadcastEntityEvent(Entity e, byte b) {
      if (!(e instanceof Ravager)) { super.broadcastEntityEvent(e, b); return; }
      var o = new JsonObject(); o.addProperty("entity_event", (int)b);
      sounds.computeIfAbsent(e, k -> new ArrayList<>()).add(o);
    }
    void record(net.minecraft.world.entity.Mob m, JsonObject row) throws Exception {
      if (!(m instanceof Ravager r)) return;
      var data = row.getAsJsonObject("data");
      for (var name : List.of("attackTick", "stunnedTick", "roarTick"))
        data.addProperty(name, MobAiOracle.field(Ravager.class, name).getInt(r));
    }
    // A scene run while mobs may not grief, or drop nothing, says so.
    void scene(JsonObject out) {
      if (!rules.get(GameRules.MOB_GRIEFING)) out.addProperty("mob_griefing", false);
      if (!rules.get(GameRules.MOB_DROPS)) out.addProperty("mob_drops", false);
    }
  }

  static JsonObject cases(Probe level) throws Exception {
    var stone = Blocks.STONE.defaultBlockState();
    var cases = new JsonArray();
    var floor = MobAiOracle.floor(63, 24, stone);
    // A ravager goes for a survival player and hits it, standing still for
    // each hit's ten ticks.
    cases.add(MobAiOracle.run(level, "ravager_melee", floor,
      List.of(new MobAiOracle.Spawn("minecraft:ravager", new Vec3(.5, 64, .5), 0, 317L)),
      List.of(new MobAiOracle.Stand(new Vec3(6.5, 64, 4.5), "survival", null)), List.of(), 200));
    // Hit by a player behind a wall of leaves, it walks into the wall and
    // breaks the leaves its box meets.
    var leafy = new ArrayList<>(floor);
    for (int x = -3; x <= 3; x++) for (int y = 64; y <= 66; y++)
      leafy.add(new MobAiOracle.Block(x, y, 4, Blocks.OAK_LEAVES.defaultBlockState()));
    cases.add(MobAiOracle.run(level, "ravager_leaves", leafy,
      List.of(new MobAiOracle.Spawn("minecraft:ravager", new Vec3(.5, 64, .5), 0, 331L)),
      List.of(new MobAiOracle.Stand(new Vec3(.5, 64, 9.5), "survival", null)), List.of(new MobAiOracle.Hit(3, 0, 0, 1.0F)), 120));
    // While mobs may not grief it jumps at the wall instead.
    level.rules.set(GameRules.MOB_GRIEFING, false, null);
    cases.add(MobAiOracle.run(level, "ravager_leaves_no_griefing", leafy,
      List.of(new MobAiOracle.Spawn("minecraft:ravager", new Vec3(.5, 64, .5), 0, 331L)),
      List.of(new MobAiOracle.Stand(new Vec3(.5, 64, 9.5), "survival", null)), List.of(new MobAiOracle.Hit(3, 0, 0, 1.0F)), 120));
    level.rules.set(GameRules.MOB_GRIEFING, true, null);
    // A player standing in it blocks its hits with a shield: half the time
    // it is stunned for 40 ticks, then roars (the player blocks that too);
    // else it throws the player back. Where they stand the pushes are none.
    cases.add(MobAiOracle.run(level, "ravager_shield", floor,
      List.of(new MobAiOracle.Spawn("minecraft:ravager", new Vec3(.5, 64, .5), 0, 337L)),
      List.of(new MobAiOracle.Stand(new Vec3(.5, 64, .5), "survival:shield", null)), List.of(), 240));
    // VMC-044e4: a pillager riding a ravager killed before the first tick.
    // It sits on the body through its death animation (a dead vehicle runs
    // no goals, so the rider's navigation, its vehicle's, stays idle) and is
    // put down where it sits, at least at the vehicle's feet, when the body
    // goes; then it walks on alone. Nothing drops (no experience orbs). It
    // starts a block up: a sound is the mob's where it plays.
    level.rules.set(GameRules.MOB_DROPS, false, null);
    cases.add(MobAiOracle.run(level, "ravager_dies_rider", floor,
      List.of(new MobAiOracle.Spawn("minecraft:ravager", new Vec3(.5, 64, .5), 0, 347L),
        new MobAiOracle.Spawn("minecraft:pillager", new Vec3(.5, 65, .5), 0, 349L, Map.of("vehicle", 0, "mainhand", "minecraft:crossbow"))),
      List.of(new MobAiOracle.Stand(new Vec3(4.5, 64, .5), "creative", null)), List.of(new MobAiOracle.Hit(0, 0, 0, 200.0F)), 60));
    level.rules.set(GameRules.MOB_DROPS, true, null);
    var out = new JsonObject(); out.addProperty("version", "26.3");
    out.addProperty("server_sha1", "33680f5f2ac32864d6d7cf5e56a705fdb3e05f4c"); out.add("cases", cases);
    return out;
  }

  public static void main(String[] args) throws Exception {
    var level = MobAiOracle.setup(Probe.class);
    if (!args[0].equals("cases")) throw new IllegalArgumentException("usage: RavagerOracle cases OUT.json");
    var out = cases(level);
    Files.writeString(java.nio.file.Path.of(args[1]), new GsonBuilder().disableHtmlEscaping().serializeNulls().create().toJson(out));
    System.out.println("PASS: " + out.getAsJsonArray("cases").size() + " vanilla ravager traces (melee, leaves, leaves without griefing, shield, a rider put down).");
  }
}
