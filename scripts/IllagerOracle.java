import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.phys.Vec3;

/**
 * Illagers and raiders (VMC-044d) ticking with their own goals, in
 * MobAiOracle's probe level and trace format (`MobAiOracle.run`): each tick
 * every mob's position, motion, rotations, random, goals, target, path, hits,
 * sounds and its patrol. `cases OUT` writes the traces `check_mob_ai.exs`
 * replays.
 */
public class IllagerOracle {
  static JsonObject cases(MobAiOracle.Probe level) throws Exception {
    var stone = Blocks.STONE.defaultBlockState();
    var cases = new JsonArray();
    var floor = MobAiOracle.floor(63, 24, stone);
    // VMC-044d1: a vindicator goes for a survival player and hits it.
    cases.add(MobAiOracle.run(level, "vindicator_melee", floor,
      List.of(new MobAiOracle.Spawn("minecraft:vindicator", new Vec3(.5, 64, .5), 0, 211L, Map.of("mainhand", "minecraft:iron_axe"))),
      List.of(new MobAiOracle.Stand(new Vec3(6.5, 64, 4.5), "survival", null)), List.of(), 200));
    // It goes for an iron golem held still and hits it (the scene ends as
    // they touch: a mob without AI is pushed once a tick, not twice).
    cases.add(MobAiOracle.run(level, "vindicator_golem", floor,
      List.of(new MobAiOracle.Spawn("minecraft:vindicator", new Vec3(.5, 64, .5), 0, 223L, Map.of("mainhand", "minecraft:iron_axe")),
        new MobAiOracle.Spawn("minecraft:iron_golem", new Vec3(-6.5, 64, 3.5), 90, 227L, Map.of("no_ai", true))),
      List.of(), List.of(), 53));
    // A patrol: its leader walks toward its target in ten-block steps and
    // hands each step to the vindicator with it.
    var target = new int[] {60, 64, 8};
    cases.add(MobAiOracle.run(level, "vindicator_patrol", floor,
      List.of(new MobAiOracle.Spawn("minecraft:vindicator", new Vec3(.5, 64, .5), 0, 229L,
          Map.of("patrol_leader", true, "patrolling", true, "patrol_target", target)),
        new MobAiOracle.Spawn("minecraft:vindicator", new Vec3(-2.5, 64, 1.5), 0, 233L, Map.of("patrolling", true, "patrol_target", target))),
      List.of(), List.of(), 400));
    // Alone, a patrolling vindicator stops patrolling.
    cases.add(MobAiOracle.run(level, "vindicator_patrol_alone", floor,
      List.of(new MobAiOracle.Spawn("minecraft:vindicator", new Vec3(.5, 64, .5), 0, 239L, Map.of("patrolling", true, "patrol_target", target))),
      List.of(), List.of(), 120));
    // A patrol sees a player just within its follow range: it holds its
    // ground, looks at the player and shouts it to the other.
    cases.add(MobAiOracle.run(level, "vindicator_hold_ground", floor,
      List.of(new MobAiOracle.Spawn("minecraft:vindicator", new Vec3(.5, 64, .5), 0, 241L,
          Map.of("patrol_leader", true, "patrolling", true, "patrol_target", target, "mainhand", "minecraft:iron_axe")),
        new MobAiOracle.Spawn("minecraft:vindicator", new Vec3(-2.5, 64, 1.5), 0, 251L,
          Map.of("patrolling", true, "patrol_target", target, "mainhand", "minecraft:iron_axe"))),
      List.of(new MobAiOracle.Stand(new Vec3(11.5, 64, .5), "survival", null)), List.of(), 200));
    // Named Johnny, it goes for a cow; the vindicator beside it is an ally
    // (the scene ends before the kill: a mob without AI keeps no knockback).
    cases.add(MobAiOracle.run(level, "vindicator_johnny", floor,
      List.of(new MobAiOracle.Spawn("minecraft:vindicator", new Vec3(.5, 64, .5), 0, 257L, Map.of("name", "Johnny", "mainhand", "minecraft:iron_axe")),
        new MobAiOracle.Spawn("minecraft:vindicator", new Vec3(-2.5, 64, -2.5), 0, 263L, Map.of("no_ai", true)),
        new MobAiOracle.Spawn("minecraft:cow", new Vec3(6.5, 64, 3.5), 0, 269L, Map.of("no_ai", true))),
      List.of(new MobAiOracle.Stand(new Vec3(-12.5, 64, 9.5), "creative", null)), List.of(), 42));
    // A witch walks with a vindicator's patrol.
    cases.add(MobAiOracle.run(level, "witch_patrol", floor,
      List.of(new MobAiOracle.Spawn("minecraft:vindicator", new Vec3(.5, 64, .5), 0, 271L,
          Map.of("patrol_leader", true, "patrolling", true, "patrol_target", target)),
        new MobAiOracle.Spawn("minecraft:witch", new Vec3(-2.5, 64, 1.5), 0, 277L, Map.of("patrolling", true, "patrol_target", target))),
      List.of(), List.of(), 400));
    var out = new JsonObject(); out.addProperty("version", "26.3");
    out.addProperty("server_sha1", "33680f5f2ac32864d6d7cf5e56a705fdb3e05f4c"); out.add("cases", cases);
    return out;
  }

  public static void main(String[] args) throws Exception {
    var level = MobAiOracle.setup();
    if (!args[0].equals("cases")) throw new IllegalArgumentException("usage: IllagerOracle cases OUT.json");
    var out = cases(level);
    Files.writeString(java.nio.file.Path.of(args[1]), new GsonBuilder().disableHtmlEscaping().serializeNulls().create().toJson(out));
    System.out.println("PASS: " + out.getAsJsonArray("cases").size() + " vanilla illager traces (vindicator melee, golem, patrol, patrol alone, hold ground, Johnny; witch patrol).");
  }
}
