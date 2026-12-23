import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.BlockPos;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.monster.creaking.Creaking;
import net.minecraft.world.entity.player.Player;
import net.minecraft.world.level.GameType;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.block.entity.*;
import net.minecraft.world.phys.Vec3;

/**
 * Creakings (VMC-043m4) ticking whole, in MobAiOracle's probe level and
 * trace format (`MobAiOracle.run`): looked at and not, through glass, fences
 * and a carved pumpkin, bound to a heart or free, struck, let go of and torn
 * down. Its players turn, move and change mode at set ticks. `cases OUT`
 * writes the traces `check_mob_ai.exs` replays.
 */
public class CreakingOracle {
  /** Before tick `tick` player `player` looks by `yaw` and `pitch`, from `at` (null: where it is), in `mode` (null: its own). */
  record Turn(int tick, int player, float yaw, float pitch, Vec3 at, String mode) {
    Turn(int tick, int player, float yaw, float pitch) { this(tick, player, yaw, pitch, null, null); }
  }
  /** Before tick `tick` the heart of creaking 0 lets go of it (`lost`), or breaks by player `player` (-1 nobody). */
  record Heart(int tick, String what, int player) {}

  static final BlockPos HOME = new BlockPos(0, 62, 0);

  /** A heart that holds creaking 0 until it is lost, and tells what it feels. */
  static class Holder extends CreakingHeartBlockEntity {
    Grove grove;
    Holder(Grove grove) { super(HOME, Blocks.CREAKING_HEART.defaultBlockState()); this.grove = grove; }
    public boolean isProtector(Creaking c) { return !grove.lost; }
    public void creakingHurt() {
      var o = new JsonObject(); o.addProperty("heart_hurt", true);
      grove.sounds.computeIfAbsent(grove.current, k -> new ArrayList<>()).add(o);
    }
  }

  static class Grove extends MobAiOracle.Probe {
    List<Turn> turns; List<Heart> hearts; List<Mob> made; boolean bound, lost; int tick, end; Holder holder;

    // Who struck a bound one is who it sees; a free one's damage would ask the listed player for advancements.
    Player hitter(Player found, Player listed) { return bound ? listed : found; }

    void prepare(Mob m, int index) {
      made.add(m);
      if (bound && m instanceof Creaking c) c.setTransient(HOME);
    }

    void before(int t) throws Exception {
      if (end >= 0) return;
      for (var u : turns) if (u.tick == t) {
        var p = players().get(u.player);
        if (u.at != null) p.snapTo(u.at.x, u.at.y, u.at.z, u.yaw, u.pitch);
        p.setYRot(u.yaw); p.setXRot(u.pitch); p.setYHeadRot(u.yaw); p.setOldPosAndRot(); p.yHeadRotO = u.yaw;
        if (u.mode != null) ((MobAiOracle.ServerFighter)(Object)p).mode = GameType.byName(u.mode);
        if (u.mode != null) p.getAbilities().invulnerable = p.isCreative();
      }
      for (var h : hearts) if (h.tick == t) {
        if (h.what.equals("lost")) { lost = true; continue; }
        // `removeProtector`.
        var c = (Creaking)made.get(0); current = c;
        c.creakingDeathEffects(h.player < 0 ? damageSources().generic() : damageSources().playerAttack(players().get(h.player)));
        c.setTearingDown();
        c.setHealth(0.0F);
        current = null;
      }
    }

    void record(Mob m, JsonObject row) throws Exception {
      if (m != made.get(0)) return;
      tick++;
      if (m.isRemoved() && end < 0) end = tick;
    }

    void scene(JsonObject out) {
      var ts = new JsonArray();
      for (var u : turns) {
        var o = new JsonObject(); o.addProperty("tick", u.tick); o.addProperty("player", u.player);
        o.addProperty("yaw", Float.floatToRawIntBits(u.yaw)); o.addProperty("pitch", Float.floatToRawIntBits(u.pitch));
        if (u.at != null) o.add("at", MobAiOracle.bits(u.at));
        if (u.mode != null) o.addProperty("mode", u.mode);
        ts.add(o);
      }
      out.add("turns", ts);
      var hs = new JsonArray();
      for (var h : hearts) { var o = new JsonObject(); o.addProperty("tick", h.tick); o.addProperty("what", h.what); o.addProperty("player", h.player); hs.add(o); }
      out.add("hearts", hs);
      // One gone ends its scene.
      if (end >= 0) {
        var ticks = out.getAsJsonArray("ticks");
        while (ticks.size() > end) ticks.remove(ticks.size() - 1);
      }
    }

    public BlockEntity getBlockEntity(BlockPos p) {
      if (!bound || !p.equals(HOME)) return super.getBlockEntity(p);
      if (holder == null || holder.grove != this) holder = new Holder(this);
      return holder;
    }

    public void broadcastEntityEvent(Entity e, byte b) {
      if (!(e instanceof Creaking)) { super.broadcastEntityEvent(e, b); return; }
      var o = new JsonObject(); o.addProperty("entity_event", (int)b);
      sounds.computeIfAbsent(e, k -> new ArrayList<>()).add(o);
    }
  }

  static JsonObject run(Grove level, String name, boolean bound, List<Turn> turns, List<Heart> hearts, List<MobAiOracle.Block> blocks,
      List<MobAiOracle.Spawn> spawns, List<MobAiOracle.Stand> stands, List<MobAiOracle.Hit> hits, int ticks) throws Exception {
    level.turns = turns; level.hearts = hearts; level.made = new ArrayList<>(); level.bound = bound; level.lost = false; level.tick = 0; level.end = -1;
    return MobAiOracle.run(level, name, blocks, spawns, stands, hits, ticks);
  }

  static MobAiOracle.Spawn creaking(double x, double y, double z, long seed) {
    return new MobAiOracle.Spawn("minecraft:creaking", new Vec3(x, y, z), 0, seed);
  }

  static MobAiOracle.Stand stand(double x, double z, String mode, float yaw) { return stand(x, 64, z, mode, null, yaw); }
  static MobAiOracle.Stand stand(double x, double y, double z, String mode, String head, float yaw) {
    return new MobAiOracle.Stand(new Vec3(x, y, z), mode, null, head, yaw, 0);
  }

  static JsonObject cases(Grove level) throws Exception {
    var grass = Blocks.GRASS_BLOCK.defaultBlockState();
    var stone = Blocks.STONE.defaultBlockState();
    var floor = MobAiOracle.floor(63, 18, grass);
    var none = List.<Turn>of(); var kept = List.<Heart>of(); var unhit = List.<MobAiOracle.Hit>of();
    // Yaws: 0 looks south (+z), 180 north, 90 west (-x), -90 east.
    var cases = new JsonArray();
    // Nobody to fight: it strolls, looks about and creaks.
    cases.add(run(level, "creaking_idle", false, none, kept, floor, List.of(creaking(.5, 64, .5, 701L)),
      List.of(stand(6.5, 3.5, "creative", 90)), unhit, 900));
    cases.add(run(level, "creaking_alone", true, none, kept, floor, List.of(creaking(.5, 64, .5, 709L)), List.of(), unhit, 500));
    // Looked at from near it wakes, freezes, comes whenever nobody looks, and strikes.
    var watched = List.of(new Turn(40, 0, 180, 0), new Turn(90, 0, 0, 0), new Turn(110, 0, 180, 0), new Turn(150, 0, 0, 0), new Turn(300, 0, 180, 0),
      new Turn(340, 0, 90, 20));
    cases.add(run(level, "creaking_watched", true, watched, kept, floor, List.of(creaking(.5, 64, .5, 719L)),
      List.of(stand(.5, 8.5, "survival", 0)), unhit, 500));
    // Free, struck while it chases, it dies at once.
    cases.add(run(level, "creaking_struck", false, watched, kept, floor, List.of(creaking(.5, 64, .5, 727L)),
      List.of(stand(.5, 8.5, "survival", 0)), List.of(new MobAiOracle.Hit(140, 0, 0, 0.5F), new MobAiOracle.Hit(170, 0, 0, 4.0F)), 240));
    // From afar a look does nothing until it is near.
    cases.add(run(level, "creaking_far", true, List.of(new Turn(120, 0, 180, 0, new Vec3(.5, 64, 8.5), null), new Turn(125, 0, 0, 0)), kept, floor,
      List.of(creaking(.5, 64, .5, 733L)), List.of(stand(.5, 16.5, "survival", 180)), unhit, 300));
    // A carved pumpkin's look wakes it but does not hold it.
    cases.add(run(level, "creaking_pumpkin", true, List.of(new Turn(30, 0, 180, 0)), kept, floor, List.of(creaking(.5, 64, .5, 739L)),
      List.of(stand(.5, 64, 7.5, "survival", "minecraft:carved_pumpkin", 0)), unhit, 250));
    // Seen through glass, over snow and past a fence, but not through stone, soul sand or powder snow.
    var walls = MobAiOracle.scene(floor, MobAiOracle.box(-2, 64, 3, 2, 67, 3, Blocks.GLASS.defaultBlockState()));
    cases.add(run(level, "creaking_glass", true, List.of(new Turn(30, 0, 180, 0), new Turn(80, 0, 0, 0)), kept, walls, List.of(creaking(.5, 64, .5, 743L)),
      List.of(stand(.5, 6.5, "survival", 0)), unhit, 260));
    int s = 0;
    for (var block : List.of(Blocks.STONE, Blocks.POWDER_SNOW, Blocks.OAK_FENCE, Blocks.IRON_BARS, Blocks.OAK_LEAVES, Blocks.TINTED_GLASS, Blocks.MUD, Blocks.SHORT_GRASS)) {
      var wall = MobAiOracle.scene(floor, MobAiOracle.box(-2, 64, 3, 2, 67, 3, block.defaultBlockState()));
      cases.add(run(level, "creaking_behind_" + net.minecraft.core.registries.BuiltInRegistries.BLOCK.getKey(block).getPath(), true,
        List.of(new Turn(10, 0, 180, 0), new Turn(40, 0, 190, 5), new Turn(60, 0, 0, 0)), kept, wall, List.of(creaking(.5, 64, .5, 751L + 2 * s++)),
        List.of(stand(.5, 6.5, "survival", 0)), unhit, block == Blocks.POWDER_SNOW ? 60 : 120)); // mobs do not freeze here yet
    }
    // At the cone's edge, from above and past its feet.
    cases.add(run(level, "creaking_edges", true, List.of(new Turn(10, 0, 115, 0), new Turn(14, 0, 122, 0), new Turn(20, 0, 60, 0), new Turn(26, 0, 178, 58),
      new Turn(32, 0, 178, 66), new Turn(38, 0, 178, -62), new Turn(44, 0, 178, -50), new Turn(50, 0, 0, 0)), kept, floor, List.of(creaking(.5, 64, .5, 773L)),
      List.of(stand(.5, 5.5, "survival", 0)), unhit, 160));
    // Two watch in turn; then neither can be fought any more and it calms down.
    cases.add(run(level, "creaking_two", true, List.of(new Turn(20, 0, 180, 0), new Turn(60, 0, 0, 0), new Turn(60, 1, 0, 0), new Turn(90, 1, 180, 0),
      new Turn(220, 0, 0, 0, null, "creative"), new Turn(260, 1, 180, 0, null, "creative")), kept, floor, List.of(creaking(.5, 64, .5, 787L)),
      List.of(stand(.5, 8.5, "survival", 0), stand(2.5, -8.5, "survival", 180)), unhit, 500));
    // Bound to its heart it only sways; its heart feels it.
    cases.add(run(level, "creaking_sways", true, List.of(new Turn(20, 0, 180, 0), new Turn(80, 0, 0, 0)), kept, floor, List.of(creaking(.5, 64, .5, 797L)),
      List.of(stand(.5, 4.5, "survival", 0)), List.of(new MobAiOracle.Hit(10, 0, 0, 9.0F), new MobAiOracle.Hit(14, 0, 0, 9.0F), new MobAiOracle.Hit(18, 0, 0, 9.0F),
        new MobAiOracle.Hit(19, 0, 0, 9.0F), new MobAiOracle.Hit(40, 0, 0, 9.0F), new MobAiOracle.Hit(100, 0, 0, 9.0F)), 200));
    // Its heart is gone, or breaks by a player or on its own.
    cases.add(run(level, "creaking_lost", true, none, List.of(new Heart(60, "lost", -1)), floor, List.of(creaking(.5, 64, .5, 809L)),
      List.of(stand(6.5, 3.5, "survival", 0)), unhit, 120));
    cases.add(run(level, "creaking_torn", true, List.of(new Turn(20, 0, 180, 0), new Turn(40, 0, 0, 0)), List.of(new Heart(60, "torn", 0)), floor,
      List.of(creaking(.5, 64, .5, 811L)), List.of(stand(.5, 8.5, "survival", 0)), unhit, 140));
    cases.add(run(level, "creaking_torn_alone", true, none, List.of(new Heart(30, "torn", -1)), floor, List.of(creaking(.5, 64, .5, 821L)),
      List.of(), unhit, 120));
    // In water it swims.
    var lake = MobAiOracle.scene(MobAiOracle.floor(59, 14, stone), MobAiOracle.box(-14, 60, -14, 14, 62, 14, Blocks.WATER.defaultBlockState()),
      MobAiOracle.box(8, 60, -14, 14, 62, 14, grass));
    cases.add(run(level, "creaking_swim", true, List.of(new Turn(20, 0, 90, 0), new Turn(50, 0, -90, 0), new Turn(120, 0, 90, 0), new Turn(150, 0, -90, 0)), kept, lake,
      List.of(creaking(.5, 61, .5, 823L)), List.of(stand(9.5, 63, 2.5, "survival", null, -90)), unhit, 400));
    // What a free one goes round, one with a heart walks through.
    var hazards = MobAiOracle.scene(floor, MobAiOracle.box(-4, 64, 3, 4, 64, 4, Blocks.FIRE.defaultBlockState()), MobAiOracle.box(-18, 64, 6, 3, 65, 6, stone));
    for (boolean bound : List.of(true, false))
      cases.add(run(level, bound ? "creaking_fire_bound" : "creaking_fire_free", bound, List.of(new Turn(20, 0, 180, 20, new Vec3(.5, 66, 6.5), null), new Turn(44, 0, 0, 0, new Vec3(.5, 64, 9.5), null)), kept, hazards,
        List.of(creaking(.5, 64, .5, 829L)), List.of(stand(.5, 9.5, "survival", 0)), unhit, 300));
    // Its heart holds it back: 32 blocks and no farther.
    var road = MobAiOracle.box(-2, 63, -2, 2, 63, 46, stone);
    cases.add(run(level, "creaking_leash", true, List.of(new Turn(10, 0, 180, 0), new Turn(40, 0, 0, 0)), kept, road, List.of(creaking(.5, 64, 24.5, 839L)),
      List.of(stand(.5, 34.5, "survival", 0)), unhit, 300));
    // Around walls and up steps to a player.
    var maze = MobAiOracle.scene(floor, MobAiOracle.box(3, 64, -8, 3, 68, 6, stone), MobAiOracle.box(6, 64, -2, 12, 64, 8, stone),
      MobAiOracle.box(8, 65, 0, 12, 65, 8, stone));
    cases.add(run(level, "creaking_walls", true, List.of(new Turn(20, 0, 90, 0, new Vec3(-2.5, 64, 8.5), null), new Turn(44, 0, -90, 0, new Vec3(10.5, 66, 4.5), null)),
      kept, maze, List.of(creaking(-6.5, 64, 8.5, 853L)), List.of(stand(10.5, 66, 4.5, "survival", null, 90)), unhit, 500));
    var out = new JsonObject(); out.addProperty("version", "26.3");
    out.addProperty("server_sha1", "33680f5f2ac32864d6d7cf5e56a705fdb3e05f4c"); out.add("cases", cases);
    return out;
  }

  public static void main(String[] args) throws Exception {
    if (!args[0].equals("cases")) throw new IllegalArgumentException("usage: CreakingOracle cases OUT.json");
    var level = MobAiOracle.setup(Grove.class);
    var out = cases(level);
    var text = new GsonBuilder().disableHtmlEscaping().serializeNulls().create().toJson(out);
    Files.writeString(java.nio.file.Path.of(args[1]), text);
    for (var needed : List.of("\"can_move\":false", "\"active\":true", "\"tearing_down\":true", "\"entity_event\":4", "\"entity_event\":66", "\"entity_event\":3",
        "\"heart_hurt\":true", "creaking.activate", "creaking.deactivate", "\"minecraft:entity.creaking.freeze\"", "creaking.unfreeze", "creaking.sway", "creaking.twitch",
        "creaking.ambient", "creaking.death", "creaking.attack", "minecraft:mob_attack"))
      if (!text.contains(needed)) throw new AssertionError("no scene shows " + needed);
    for (var c : out.getAsJsonArray("cases")) {
      var o = c.getAsJsonObject(); int frozen = 0, active = 0, hits = 0;
      for (var t : o.getAsJsonArray("ticks")) {
        var r = t.getAsJsonArray().get(0).getAsJsonObject(); var d = r.getAsJsonObject("data");
        if (!d.get("can_move").getAsBoolean()) frozen++;
        if (d.get("active").getAsBoolean()) active++;
        hits += r.getAsJsonArray("hits").size();
      }
      System.out.println(o.get("name").getAsString() + " ticks " + o.getAsJsonArray("ticks").size() + " frozen " + frozen + " active " + active + " hits " + hits);
    }
    System.out.println("PASS: " + out.getAsJsonArray("cases").size() + " vanilla traces of creakings");
  }
}
