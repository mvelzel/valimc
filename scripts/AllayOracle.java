import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.BlockPos;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.ai.memory.MemoryModuleType;
import net.minecraft.world.entity.animal.allay.Allay;
import net.minecraft.world.item.ItemStack;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.gameevent.GameEvent;
import net.minecraft.world.level.gameevent.vibrations.VibrationInfo;
import net.minecraft.world.phys.Vec3;

/**
 * Allays (VMC-043l2) ticking whole, in MobAiOracle's probe level and trace
 * format (`MobAiOracle.run`): flying about, collecting, delivering to a
 * player and a note block, coming back, dancing, panicking and swimming.
 * `cases OUT` writes the traces `check_mob_ai.exs` replays.
 */
public class AllayOracle {
  /** What a scene sets on mob `index`: the player it likes, what it carries, its duplication cooldown, burning ticks, health. */
  record Prep(int index, int liked, ItemStack carried, int duplication, int fire, float health) {
    Prep(int index, int liked) { this(index, liked, ItemStack.EMPTY, 0, 0, 20); }
  }

  /** At tick `tick` a note block at `at` reaches allay 0. */
  record Note(int tick, BlockPos at) {}

  /** Before tick `tick` a jukebox at `at` sounds or stops. */
  record Music(int tick, BlockPos at, boolean playing) {}

  /** Gives the scene's players what mobs that deliver to or are hit by them read: a game mode and empty advancements. */
  static void connect(MobAiOracle.Probe level) throws Exception {
    for (var p : level.players()) if (p.gameMode == null) {
      var mode = (net.minecraft.server.level.ServerPlayerGameMode)MobAiOracle.unsafe.allocateInstance(net.minecraft.server.level.ServerPlayerGameMode.class);
      MobAiOracle.field(net.minecraft.server.level.ServerPlayerGameMode.class, "gameModeForPlayer").set(mode, p.gameMode());
      MobAiOracle.setFinal(net.minecraft.server.level.ServerPlayer.class, "gameMode", p, mode);
      var advancements = MobAiOracle.unsafe.allocateInstance(net.minecraft.server.PlayerAdvancements.class);
      MobAiOracle.setFinal(net.minecraft.server.PlayerAdvancements.class, "activeTriggers", advancements, new java.util.HashMap<>());
      MobAiOracle.setFinal(net.minecraft.server.level.ServerPlayer.class, "advancements", p, advancements);
    }
  }

  static class Glade extends MobAiOracle.Probe {
    List<Prep> preps; List<Note> notes; List<Music> music; Allay first; int tick;

    void prepare(Mob m, int index) {
      if (!(m instanceof Allay a)) return;
      if (first == null) first = a;
      // Its deliveries read and tell the player's connection.
      try {
        connect(this);
        for (var p : preps) if (p.index == index) {
          if (p.liked > 0) a.getBrain().setMemory(MemoryModuleType.LIKED_PLAYER, players().get(p.liked - 1).getUUID());
          if (!p.carried.isEmpty()) a.getInventory().setItem(0, p.carried.copy());
          if (p.duplication > 0) MobAiOracle.field(Allay.class, "duplicationCooldown").setLong(a, p.duplication);
          if (p.fire > 0) a.setRemainingFireTicks(p.fire);
          a.setHealth(p.health);
        }
      } catch (Exception e) { throw new RuntimeException(e); }
      if (first == a) happen(0);
    }

    void happen(int t) {
      for (var n : notes) if (n.tick == t) {
        var data = first.getVibrationData();
        data.setCurrentVibration(new VibrationInfo(GameEvent.NOTE_BLOCK_PLAY, 1.0F, Vec3.atCenterOf(n.at), null, null, null));
        data.setTravelTimeInTicks(1);
      }
      for (var s : music) if (s.tick == t) first.setJukeboxPlaying(s.at, s.playing);
    }

    void record(Mob m, JsonObject row) {
      if (m == first) happen(++tick);
    }

    static JsonArray cell(BlockPos p) { var a = new JsonArray(); a.add(p.getX()); a.add(p.getY()); a.add(p.getZ()); return a; }

    void scene(JsonObject out) {
      var ps = new JsonArray();
      for (var p : preps) if (p.fire > 0) {
        var o = new JsonObject(); o.addProperty("index", p.index); o.add("equipment", new JsonObject());
        o.addProperty("baby", false); o.addProperty("loot", true); o.addProperty("fire", p.fire); o.add("flags", new JsonArray());
        ps.add(o);
      }
      out.add("prepare", ps);
      var ns = new JsonArray();
      for (var n : notes) {
        var o = new JsonObject(); o.addProperty("tick", n.tick); o.add("at", cell(n.at));
        o.add("source", JsonNull.INSTANCE); o.add("owner", JsonNull.INSTANCE); ns.add(o);
      }
      out.add("vibrations", ns);
      var ms = new JsonArray();
      for (var s : music) {
        var o = new JsonObject(); o.addProperty("tick", s.tick); o.add("at", cell(s.at)); o.addProperty("playing", s.playing); ms.add(o);
      }
      out.add("music", ms);
    }
  }

  static JsonObject run(Glade level, String name, List<Prep> preps, List<Note> notes, List<Music> music, List<MobAiOracle.Block> blocks,
      List<MobAiOracle.Spawn> spawns, List<MobAiOracle.Stand> stands, List<MobAiOracle.Hit> hits, List<MobAiOracle.Drop> drops, int ticks) throws Exception {
    level.preps = preps; level.notes = notes; level.music = music; level.first = null; level.tick = 0;
    return MobAiOracle.run(level, name, blocks, spawns, stands, hits, drops, ticks);
  }

  static MobAiOracle.Spawn allay(double x, double y, double z, long seed, String held) {
    return new MobAiOracle.Spawn("minecraft:allay", new Vec3(x, y, z), 0, seed, held == null ? Map.of() : Map.of("mainhand", held));
  }
  static MobAiOracle.Stand stand(double x, double y, double z, String mode) { return new MobAiOracle.Stand(new Vec3(x, y, z), mode, null); }
  static MobAiOracle.Drop drop(double x, double y, double z, String item, int count) { return new MobAiOracle.Drop(new Vec3(x, y, z), item, count, false); }

  static JsonObject cases(Glade level) throws Exception {
    var stone = Blocks.STONE.defaultBlockState();
    var floor = MobAiOracle.floor(63, 20, stone);
    var cases = new JsonArray();
    var none = List.<Prep>of(); var quiet = List.<Note>of(); var still = List.<Music>of();
    var unhit = List.<MobAiOracle.Hit>of(); var empty = List.<MobAiOracle.Drop>of();
    var cookie = "minecraft:cookie";
    var cookies = new ItemStack(net.minecraft.world.item.Items.COOKIE, 9);
    // It flies about, alone and with a player and a pig to look at.
    cases.add(run(level, "allay_fly", none, quiet, still, floor, List.of(allay(.5, 64, .5, 701L, null)), List.of(), unhit, empty, 900));
    cases.add(run(level, "allay_look", none, quiet, still, floor, List.of(allay(.5, 66, .5, 709L, null),
      new MobAiOracle.Spawn("minecraft:pig", new Vec3(-4.5, 64, 3.5), 0, 711L, Map.of("no_ai", true))), List.of(stand(4.5, 64, 3.5, "survival")), unhit, empty, 700));
    // It collects what it holds and throws it to its player, and leaves the rest.
    cases.add(run(level, "allay_deliver", List.of(new Prep(0, 1)), quiet, still, floor, List.of(allay(.5, 64, .5, 719L, cookie)),
      List.of(stand(8.5, 64, 6.5, "survival")), unhit, List.of(drop(-6.5, 64, -5.5, cookie, 5), drop(-7.5, 64, 4.5, "minecraft:stick", 3), drop(3.5, 64, -8.5, cookie, 2)), 900));
    // With no player it keeps them, to a full stack.
    cases.add(run(level, "allay_collect", List.of(new Prep(0, 0, cookies, 40, 0, 20)), quiet, still, floor, List.of(allay(.5, 64, .5, 727L, cookie)),
      List.of(), unhit, List.of(drop(5.5, 64, 5.5, cookie, 50), drop(-6.5, 64, 2.5, cookie, 30), drop(2.5, 64, -7.5, cookie, 4)), 700));
    // What it carries goes above the note block it heard, then to its player again.
    var note = new BlockPos(-7, 64, -6);
    var stage = MobAiOracle.scene(floor, MobAiOracle.box(-7, 64, -6, -7, 64, -6, Blocks.NOTE_BLOCK.defaultBlockState()));
    cases.add(run(level, "allay_note_block", List.of(new Prep(0, 1, cookies, 0, 0, 20)), List.of(new Note(5, note), new Note(90, note)), still, stage,
      List.of(allay(3.5, 64, 3.5, 733L, cookie)), List.of(stand(9.5, 64, 8.5, "survival")), unhit, List.of(drop(0.5, 64, 9.5, cookie, 12)), 1200));
    // One that is gone is forgotten.
    cases.add(run(level, "allay_note_block_gone", List.of(new Prep(0, 1, cookies, 0, 0, 20)), List.of(new Note(3, note.above(3))), still, stage,
      List.of(allay(3.5, 64, 3.5, 739L, cookie)), List.of(stand(9.5, 64, 8.5, "creative")), unhit, empty, 200));
    // It comes back to its player, not to one that watches.
    cases.add(run(level, "allay_stay_close", List.of(new Prep(0, 1)), quiet, still, floor, List.of(allay(-16.5, 64, -15.5, 743L, cookie)),
      List.of(stand(14.5, 64, 12.5, "survival")), unhit, empty, 400));
    cases.add(run(level, "allay_spectator", List.of(new Prep(0, 1, cookies, 0, 0, 20)), quiet, still, floor, List.of(allay(-10.5, 64, -9.5, 751L, cookie)),
      List.of(stand(4.5, 64, 2.5, "spectator")), unhit, empty, 300));
    // It dances by a jukebox until that stops, is gone or is far.
    var box = new BlockPos(2, 64, 2);
    var hall = MobAiOracle.scene(floor, MobAiOracle.box(2, 64, 2, 2, 64, 2, Blocks.JUKEBOX.defaultBlockState()));
    cases.add(run(level, "allay_dance", none, quiet, List.of(new Music(10, box, true), new Music(50, box, true), new Music(170, box, false), new Music(200, box.above(2), true)),
      hall, List.of(allay(.5, 64, .5, 757L, null)), List.of(), unhit, empty, 400));
    // Hit, it flees and dances no more; the player it likes cannot hurt it.
    cases.add(run(level, "allay_panic", List.of(new Prep(0, 1)), quiet, List.of(new Music(10, box, true)), hall, List.of(allay(.5, 64, .5, 761L, cookie)),
      List.of(stand(4.5, 64, .5, "survival"), stand(-3.5, 64, 1.5, "survival")), List.of(new MobAiOracle.Hit(20, 0, 0, 4.0F), new MobAiOracle.Hit(40, 1, 0, 4.0F)), empty, 400));
    // Hurt, it heals; burning, it runs, for water if there is any.
    cases.add(run(level, "allay_heal", List.of(new Prep(0, 0, ItemStack.EMPTY, 0, 0, 5.5F)), quiet, still, floor, List.of(allay(.5, 64, .5, 769L, null)), List.of(), unhit, empty, 200));
    var pond = MobAiOracle.scene(floor, MobAiOracle.box(4, 62, -4, 9, 62, 4, stone), MobAiOracle.box(4, 63, -4, 9, 63, 4, Blocks.WATER.defaultBlockState()));
    cases.add(run(level, "allay_burning", List.of(new Prep(0, 0, ItemStack.EMPTY, 0, 100, 20)), quiet, still, pond, List.of(allay(.5, 64, .5, 773L, null)), List.of(), unhit, empty, 400));
    // Out of water it swims up, and flies on.
    var lake = MobAiOracle.scene(MobAiOracle.floor(59, 14, stone), MobAiOracle.box(-14, 60, -14, 14, 62, 14, Blocks.WATER.defaultBlockState()));
    cases.add(run(level, "allay_swim", none, quiet, still, lake, List.of(allay(.5, 60, .5, 787L, null)), List.of(stand(10.5, 63, 2.5, "survival")), unhit, empty, 500));
    // Over walls and through a gap to an item and back.
    var maze = MobAiOracle.scene(floor, MobAiOracle.box(4, 64, -10, 4, 68, 10, stone), MobAiOracle.box(-4, 64, -10, -4, 66, 10, stone),
      MobAiOracle.box(-10, 67, -10, 4, 67, 10, stone), MobAiOracle.box(4, 65, 3, 4, 66, 4, Blocks.AIR.defaultBlockState()));
    cases.add(run(level, "allay_walls", List.of(new Prep(0, 1)), quiet, still, maze, List.of(allay(.5, 64, .5, 797L, cookie)),
      List.of(stand(1.5, 64, -5.5, "survival")), unhit, List.of(drop(7.5, 64, 1.5, cookie, 3), drop(-8.5, 64, 1.5, cookie, 3)), 900));
    // Two share what lies about.
    cases.add(run(level, "allay_two", List.of(new Prep(0, 1), new Prep(1, 1)), quiet, still, floor,
      List.of(allay(-3.5, 64, .5, 809L, cookie), allay(3.5, 65, 2.5, 811L, "minecraft:stick")), List.of(stand(8.5, 64, -6.5, "adventure")), unhit,
      List.of(drop(-6.5, 64, -5.5, cookie, 5), drop(-7.5, 64, 4.5, "minecraft:stick", 3), drop(3.5, 64, 8.5, cookie, 2)), 700));
    var out = new JsonObject(); out.addProperty("version", "26.3");
    out.addProperty("server_sha1", "33680f5f2ac32864d6d7cf5e56a705fdb3e05f4c"); out.add("cases", cases);
    return out;
  }

  public static void main(String[] args) throws Exception {
    if (!args[0].equals("cases")) throw new IllegalArgumentException("usage: AllayOracle cases OUT.json");
    var level = MobAiOracle.setup(Glade.class);
    var out = cases(level);
    var text = new GsonBuilder().disableHtmlEscaping().serializeNulls().create().toJson(out);
    Files.writeString(java.nio.file.Path.of(args[1]), text);
    // The scenes must show it take, throw and sing.
    for (var needed : List.of("\"take\"", "\"minecraft:item\"", "allay.item_thrown", "\"dancing\":true", "\"is_panicking\"", "allay.ambient_with_item", "allay.ambient_without_item"))
      if (!text.contains(needed)) throw new AssertionError("no scene shows " + needed);
    for (var c : out.getAsJsonArray("cases")) {
      var o = c.getAsJsonObject(); int takes = 0, adds = 0, dances = 0;
      for (var t : o.getAsJsonArray("ticks")) for (var r : t.getAsJsonArray()) {
        for (var s : r.getAsJsonObject().getAsJsonArray("sounds")) { if (s.getAsJsonObject().has("take")) takes++; if (s.getAsJsonObject().has("add")) adds++; }
        var d = r.getAsJsonObject().getAsJsonObject("data"); if (d.has("dancing") && d.get("dancing").getAsBoolean()) dances++;
      }
      System.out.println(o.get("name").getAsString() + ": " + takes + " taken, " + adds + " thrown, " + dances + " ticks danced");
    }
    System.out.println("PASS: " + out.getAsJsonArray("cases").size() + " vanilla traces of allays");
  }
}
