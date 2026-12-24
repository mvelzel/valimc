import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.BlockPos;
import net.minecraft.core.Holder;
import net.minecraft.core.particles.ParticleOptions;
import net.minecraft.core.particles.ParticleTypes;
import net.minecraft.util.Unit;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.ai.memory.MemoryModuleType;
import net.minecraft.world.entity.monster.warden.*;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.gameevent.GameEvent;
import net.minecraft.world.level.gameevent.vibrations.*;
import net.minecraft.world.phys.Vec3;

/**
 * Wardens (VMC-045c) ticking whole, in MobAiOracle's probe level and trace
 * format (`MobAiOracle.run`): emerging, digging away, sniffing, roaring,
 * fighting, booming, swimming, bumped into, hit and hearing vibrations that
 * arrive at set ticks. Each spawns finalized for a reason. `cases OUT`
 * writes the traces `check_mob_ai.exs` replays.
 */
public class WardenOracle {
  /** At tick `tick` a vibration from `at` reaches warden 0: from entity `source` (player n > 0, mob index -n - 1, 0 nobody), a projectile of `owner`. */
  record Heard(int tick, BlockPos at, int source, int owner) {}

  static class Deep extends MobAiOracle.Probe {
    List<EntitySpawnReason> reasons; List<Heard> heard; List<Mob> made; int tick, end;

    // A warden compares who it is angry at with who it sees.
    net.minecraft.world.entity.player.Player hitter(net.minecraft.world.entity.player.Player found, net.minecraft.world.entity.player.Player listed) {
      try {
        var advancements = MobAiOracle.unsafe.allocateInstance(net.minecraft.server.PlayerAdvancements.class);
        MobAiOracle.setFinal(net.minecraft.server.PlayerAdvancements.class, "activeTriggers", advancements, new java.util.HashMap<>());
        MobAiOracle.setFinal(net.minecraft.server.level.ServerPlayer.class, "advancements", listed, advancements);
      } catch (Exception e) { throw new RuntimeException(e); }
      return listed;
    }

    void prepare(Mob m, int index) {
      made.add(m);
      if (!(m instanceof Warden w)) return;
      current = m;
      w.finalizeSpawn(this, getCurrentDifficultyAt(w.blockPosition()), reasons.get(index), null);
      // As `EntityType.spawn` and `SpawnUtil` end.
      w.playAmbientSound();
      current = null;
      vibrate(0);
    }

    Entity one(int n) {
      return n > 0 ? players().get(n - 1) : n < 0 ? made.get(-n - 1) : null;
    }

    // What arrives in tick `t`, as the listener's data holds it by then.
    void vibrate(int t) {
      for (var h : heard) if (h.tick == t) {
        var data = ((Warden)made.get(0)).getVibrationData();
        var source = one(h.source); var owner = one(h.owner);
        data.setCurrentVibration(new VibrationInfo(GameEvent.STEP, 1.0F, Vec3.atCenterOf(h.at),
            source == null ? null : source.getUUID(), owner == null ? null : owner.getUUID(), source));
        data.setTravelTimeInTicks(1);
      }
    }

    void record(Mob m, JsonObject row) throws Exception {
      if (m == made.get(0)) { tick++; vibrate(tick); if (m.isRemoved() && end < 0) end = tick; }
      if (!(m instanceof Warden)) return;
      // What its boom gave who it hit: the push alone.
      for (var h : row.getAsJsonArray("hits")) {
        var hit = h.getAsJsonObject();
        if (!hit.has("type") || !hit.get("type").getAsString().equals("minecraft:sonic_boom")) continue;
        for (var p : players()) if (p.getUUID().getLeastSignificantBits() == hit.get("player").getAsLong()) {
          hit.add("push", MobAiOracle.bits(p.getDeltaMovement()));
          p.setDeltaMovement(Vec3.ZERO);
        }
      }
    }

    void scene(JsonObject out) {
      var ps = new JsonArray();
      for (int i = 0; i < reasons.size(); i++) {
        var o = new JsonObject(); o.addProperty("index", i); o.add("equipment", new JsonObject());
        o.addProperty("baby", false); o.addProperty("loot", false); o.addProperty("fire", 0); o.add("flags", new JsonArray());
        if (reasons.get(i) != null) o.addProperty("finalize", reasons.get(i).name().toLowerCase());
        ps.add(o);
      }
      out.add("prepare", ps);
      var hs = new JsonArray();
      for (var h : heard) {
        var o = new JsonObject(); o.addProperty("tick", h.tick);
        var at = new JsonArray(); at.add(h.at.getX()); at.add(h.at.getY()); at.add(h.at.getZ()); o.add("at", at);
        o.add("source", ref(h.source)); o.add("owner", ref(h.owner)); hs.add(o);
      }
      out.add("vibrations", hs);
      // A warden gone ends its scene.
      if (end >= 0) {
        var ticks = out.getAsJsonArray("ticks");
        while (ticks.size() > end) ticks.remove(ticks.size() - 1);
      }
    }

    JsonElement ref(int n) {
      if (n == 0) return JsonNull.INSTANCE;
      var a = new JsonArray(); a.add(n > 0 ? "player" : "mob"); a.add(n > 0 ? n : one(n).getId());
      return a;
    }

    // Whom its darkness finds, by the mode their connection would hold.
    public List<net.minecraft.server.level.ServerPlayer> getPlayers(java.util.function.Predicate<? super net.minecraft.server.level.ServerPlayer> test, int limit) {
      try {
        for (var p : players()) if (p.gameMode == null) {
          var mode = (net.minecraft.server.level.ServerPlayerGameMode)MobAiOracle.unsafe.allocateInstance(net.minecraft.server.level.ServerPlayerGameMode.class);
          MobAiOracle.field(net.minecraft.server.level.ServerPlayerGameMode.class, "gameModeForPlayer").set(mode, p.gameMode());
          MobAiOracle.setFinal(net.minecraft.server.level.ServerPlayer.class, "gameMode", p, mode);
        }
      } catch (Exception e) { throw new RuntimeException(e); }
      return players().stream().filter(test).limit(limit).toList();
    }

    public void broadcastEntityEvent(Entity e, byte b) {
      if (!(e instanceof Warden)) { super.broadcastEntityEvent(e, b); return; }
      var o = new JsonObject(); o.addProperty("entity_event", (int)b);
      sounds.computeIfAbsent(e, k -> new ArrayList<>()).add(o);
    }

    // A boom's particles, one call each, which its owner sends; the others are the mob's.
    public <T extends ParticleOptions> int sendParticles(T particle, double x, double y, double z, int n, double a, double b, double c, double s) {
      if (particle != ParticleTypes.SONIC_BOOM) return super.sendParticles(particle, x, y, z, n, a, b, c, s);
      if (current instanceof Warden) {
        var o = new JsonObject(); o.add("boom", MobAiOracle.bits(new Vec3(x, y, z)));
        sounds.computeIfAbsent(current, k -> new ArrayList<>()).add(o);
      }
      return 0;
    }
  }

  static JsonObject run(Deep level, String name, EntitySpawnReason reason, List<Heard> heard, List<MobAiOracle.Block> blocks,
      List<MobAiOracle.Spawn> spawns, List<MobAiOracle.Stand> stands, List<MobAiOracle.Hit> hits, int ticks) throws Exception {
    level.reasons = new ArrayList<>(); level.heard = heard; level.made = new ArrayList<>(); level.tick = 0; level.end = -1;
    for (var s : spawns) level.reasons.add(s.type().equals("minecraft:warden") ? reason : null);
    return MobAiOracle.run(level, name, blocks, spawns, stands, hits, ticks);
  }

  static MobAiOracle.Spawn warden(double x, double y, double z, long seed) {
    return new MobAiOracle.Spawn("minecraft:warden", new Vec3(x, y, z), 0, seed);
  }

  static MobAiOracle.Stand stand(double x, double y, double z, String mode) {
    return new MobAiOracle.Stand(new Vec3(x, y, z), mode, null);
  }

  static JsonObject cases(Deep level) throws Exception {
    var stone = Blocks.DEEPSLATE.defaultBlockState();
    var floor = MobAiOracle.floor(63, 14, stone);
    var cases = new JsonArray();
    var summoned = EntitySpawnReason.TRIGGERED; var egg = EntitySpawnReason.SPAWN_ITEM_USE;
    var still = Map.<String, Object>of("no_ai", true);
    // Summoned, it digs itself out and strolls; hits on the way do nothing.
    cases.add(run(level, "warden_emerge", summoned, List.of(), floor, List.of(warden(.5, 64, .5, 401L)),
      List.of(stand(6.5, 64, 3.5, "creative")), List.of(new MobAiOracle.Hit(30, 0, 0, 5.0F)), 500));
    // A minute undisturbed, it digs away.
    cases.add(run(level, "warden_dig", egg, List.of(), floor, List.of(warden(.5, 64, .5, 409L)),
      List.of(stand(9.5, 64, 9.5, "creative")), List.of(), 1500));
    // A player near is sniffed out, roared at and fought.
    cases.add(run(level, "warden_sniff", egg, List.of(), floor, List.of(warden(.5, 64, .5, 419L)),
      List.of(stand(4.5, 64, 3.5, "survival")), List.of(), 900));
    // Farther off the sniffs only bring it closer.
    cases.add(run(level, "warden_sniff_far", egg, List.of(), floor, List.of(warden(-8.5, 64, -8.5, 421L)),
      List.of(stand(8.5, 64, 7.5, "survival")), List.of(), 900));
    // Steps it hears: nobody's, then a player's until it roars.
    cases.add(run(level, "warden_hears", egg, List.of(new Heard(20, new BlockPos(7, 64, 2), 0, 0), new Heard(140, new BlockPos(-6, 64, 5), 1, 0),
      new Heard(200, new BlockPos(-6, 64, 5), 1, 0), new Heard(260, new BlockPos(-6, 64, 5), 1, 0)), floor, List.of(warden(.5, 64, .5, 431L)),
      List.of(stand(-7.5, 64, 6.5, "survival")), List.of(), 600));
    // A player's projectiles: the first leads it where it lands, the next to the player.
    cases.add(run(level, "warden_projectiles", egg, List.of(new Heard(15, new BlockPos(6, 64, -6), 0, 1), new Heard(80, new BlockPos(6, 64, -6), 0, 1),
      new Heard(300, new BlockPos(6, 64, -6), 0, 1)), floor, List.of(warden(.5, 64, .5, 433L)),
      List.of(stand(-9.5, 64, 8.5, "survival")), List.of(), 500));
    // Hit, it fights at once.
    cases.add(run(level, "warden_hit", egg, List.of(), floor, List.of(warden(.5, 64, .5, 439L)),
      List.of(stand(3.5, 64, .5, "survival")), List.of(new MobAiOracle.Hit(10, 0, 0, 6.0F), new MobAiOracle.Hit(120, 0, 0, 6.0F)), 400));
    // Whom it cannot reach it booms at, through the block between.
    var pillar = MobAiOracle.scene(floor, MobAiOracle.box(5, 64, 0, 5, 69, 0, stone));
    cases.add(run(level, "warden_boom", egg, List.of(), pillar, List.of(warden(.5, 64, .5, 443L)),
      List.of(stand(5.5, 70, .5, "survival")), List.of(new MobAiOracle.Hit(10, 0, 0, 1.0F)), 700));
    // Who touches it angers it.
    cases.add(run(level, "warden_bumped", egg, List.of(), floor, List.of(warden(.5, 64, .5, 449L)),
      List.of(stand(1.0, 64, .9, "survival")), List.of(), 300));
    // A mob near, and the player it prefers.
    cases.add(run(level, "warden_mob", egg, List.of(new Heard(25, new BlockPos(5, 64, 5), -2, 0), new Heard(70, new BlockPos(5, 64, 5), -2, 0)),
      floor, List.of(warden(.5, 64, .5, 457L), new MobAiOracle.Spawn("minecraft:pig", new Vec3(9.5, 64, 9.5), 90, 461L, still)),
      List.of(stand(-12.5, 64, -12.5, "creative")), List.of(), 190));
    cases.add(run(level, "warden_mob_and_player", egg, List.of(new Heard(25, new BlockPos(9, 64, 9), -2, 0), new Heard(70, new BlockPos(9, 64, 9), -2, 0),
      new Heard(115, new BlockPos(9, 64, 9), -2, 0), new Heard(160, new BlockPos(-9, 64, -9), 1, 0), new Heard(205, new BlockPos(-9, 64, -9), 1, 0)),
      floor, List.of(warden(.5, 64, .5, 463L), new MobAiOracle.Spawn("minecraft:zombie", new Vec3(12.5, 64, 12.5), 90, 467L, still)),
      List.of(stand(-9.5, 64, -9.5, "survival")), List.of(), 225));
    // In water it swims.
    var pool = MobAiOracle.scene(MobAiOracle.floor(59, 14, stone), MobAiOracle.box(-14, 60, -14, 14, 62, 14, Blocks.WATER.defaultBlockState()),
      MobAiOracle.box(8, 60, -14, 14, 62, 14, stone));
    cases.add(run(level, "warden_swim", egg, List.of(), pool, List.of(warden(.5, 61, .5, 479L)),
      List.of(stand(10.5, 63, 2.5, "survival")), List.of(), 500));
    // Around walls and up steps to a player.
    var maze = MobAiOracle.scene(floor, MobAiOracle.box(3, 64, -8, 3, 68, 6, stone), MobAiOracle.box(6, 64, -2, 12, 64, 8, stone),
      MobAiOracle.box(8, 65, 0, 12, 65, 8, stone));
    cases.add(run(level, "warden_walls", egg, List.of(), maze, List.of(warden(-2.5, 64, .5, 487L)),
      List.of(stand(10.5, 66, 4.5, "survival")), List.of(new MobAiOracle.Hit(5, 0, 0, 1.0F)), 500));
    var out = new JsonObject(); out.addProperty("version", "26.3");
    out.addProperty("server_sha1", "33680f5f2ac32864d6d7cf5e56a705fdb3e05f4c"); out.add("cases", cases);
    return out;
  }

  public static void main(String[] args) throws Exception {
    if (!args[0].equals("cases")) throw new IllegalArgumentException("usage: WardenOracle cases OUT.json");
    var level = MobAiOracle.setup(Deep.class);
    var out = cases(level);
    var text = new GsonBuilder().disableHtmlEscaping().serializeNulls().create().toJson(out);
    Files.writeString(java.nio.file.Path.of(args[1]), text);
    // The scenes must show every pose, event and its boom.
    for (var needed : List.of("emerging", "digging", "roaring", "sniffing", "\"entity_event\":4", "\"entity_event\":61", "\"entity_event\":62",
        "minecraft:sonic_boom", "minecraft:darkness", "warden.listening_angry", "warden.roar"))
      if (!text.contains(needed)) throw new AssertionError("no scene shows " + needed);
    System.out.println("PASS: " + out.getAsJsonArray("cases").size() + " vanilla traces of wardens");
  }
}
