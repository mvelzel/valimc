import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.*;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.core.registries.Registries;
import net.minecraft.server.PlayerAdvancements;
import net.minecraft.server.level.ServerPlayer;
import net.minecraft.sounds.SoundEvent;
import net.minecraft.sounds.SoundSource;
import net.minecraft.stats.Stat;
import net.minecraft.world.effect.MobEffect;
import net.minecraft.world.effect.MobEffectInstance;
import net.minecraft.world.entity.Entity;
import net.minecraft.world.entity.EntityTypes;
import net.minecraft.world.entity.LivingEntity;
import net.minecraft.world.entity.ai.village.poi.PoiTypes;
import net.minecraft.world.entity.raid.Raid;
import net.minecraft.world.entity.raid.Raids;
import net.minecraft.server.level.ServerLevel;
import net.minecraft.world.level.block.Block;
import net.minecraft.world.level.block.Blocks;

/**
 * Bad Omen and Raid Omen on players (VMC-044e2): vanilla's
 * `BadOmenMobEffect`, `RaidOmenMobEffect` and `Raids.createOrExtendRaid`
 * over PatrolOracle's probe, its villages claimed bells in vanilla's
 * `PoiManager` and a real `Raids`. Each case runs steps on players (an
 * effect added, ticks of `tickEffects`, a move, a raid marked started) and
 * records after each the player's effects (every rung), the effect events it
 * raised (added, updated, removed, as the client's packets follow them),
 * the sounds, its `raid_omen_position` and the level's raids (centre, omen
 * level, started, active).
 *
 * A player's effect map iterates by effect id here: vanilla's is a
 * `HashMap` keyed by holders with identity hashes, so its order (and with it
 * which effects tick in a tick whose loop a new effect stops) changes from
 * run to run; ValiMC ticks effects in id order. A `TreeMap` keeps the
 * loop's `ConcurrentModificationException` when Bad Omen adds Raid Omen.
 */
public class OmenOracle {

  static int id(Holder<MobEffect> h) { return BuiltInRegistries.MOB_EFFECT.getId(h.value()); }

  /** A player whose effects tick as vanilla's, recording what it sends. */
  static class Body extends ServerPlayer {
    boolean spectator; JsonArray events = new JsonArray(); PlayerAdvancements none;
    private Body() { super(null, null, null, null); }
    public boolean isSpectator() { return spectator; }
    public boolean isCreative() { return false; }
    public boolean isSilent() { return false; }
    public PlayerAdvancements getAdvancements() { return none; }
    public void awardStat(Stat<?> stat, int count) {}
    void event(String kind, MobEffectInstance effect) {
      try {
        var row = new JsonArray(); row.add(kind); row.add(id(effect.getEffect()));
        row.add(kind.equals("remove") ? JsonNull.INSTANCE : StatusEffectOracle.state(effect).get(0));
        events.add(row);
      } catch (Exception e) { throw new RuntimeException(e); }
    }
    protected void onEffectAdded(MobEffectInstance effect, Entity source) { event("add", effect); }
    protected void onEffectUpdated(MobEffectInstance effect, boolean reset, Entity source) { event("update", effect); }
    protected void onEffectsRemoved(Collection<MobEffectInstance> removed) { for (var e : removed) event("remove", e); }
    void advance() { tickCount++; tickEffects(); }
  }

  /** PatrolOracle's probe with the level's raids and the sounds it plays. */
  static class Probe extends PatrolOracle.Probe {
    JsonArray sounds;
    public void playSound(Entity except, double x, double y, double z, SoundEvent sound, SoundSource source, float volume, float pitch) {
      sounds.add(sound.location().toString());
    }
  }

  static Raids raidsOf(ServerLevel level) {
    try { return (Raids) NaturalSpawnOracle.field(ServerLevel.class, "raids").get(level); }
    catch (Exception e) { throw new RuntimeException(e); }
  }

  record Case(String name, int difficulty, List<int[]> bells, int players, List<Object[]> steps) {}

  static Body body(Probe level, double[] at, boolean spectator) throws Exception {
    var u = NaturalSpawnOracle.unsafe;
    var b = (Body) u.allocateInstance(Body.class);
    b.events = new JsonArray(); b.spectator = spectator;
    b.none = (PlayerAdvancements) u.allocateInstance(PlayerAdvancements.class);
    NaturalSpawnOracle.setFinal(PlayerAdvancements.class, "activeTriggers", b.none, new IdentityHashMap<>());
    NaturalSpawnOracle.setFinal(Entity.class, "type", b, EntityTypes.PLAYER);
    NaturalSpawnOracle.field(Entity.class, "level").set(b, level);
    Map<Holder<MobEffect>, MobEffectInstance> effects = new TreeMap<>(Comparator.comparingInt(OmenOracle::id));
    NaturalSpawnOracle.setFinal(LivingEntity.class, "activeEffects", b, effects);
    NaturalSpawnOracle.place(b, EntityTypes.PLAYER, at[0], at[1], at[2]);
    return b;
  }

  static JsonObject run(Case c) throws Exception {
    var scene = PatrolOracle.plains(c.name, "minecraft:plains", c.difficulty, 0);
    for (int[] b : c.bells) scene.fill(b[0], b[1], b[2], b[0], b[1], b[2], Blocks.BELL);
    var level = (Probe) NaturalSpawnOracle.probe(scene, Probe.class);
    // PatrolOracle's village and attribute setup, on this probe.
    var patrol = PatrolOracle.probe(scene, 200_000L, c.bells);
    level.env = patrol.env; level.poi = patrol.poi; level.clock = patrol.clock;
    NaturalSpawnOracle.setFinal(ServerLevel.class, "raids", level, new Raids());
    level.sounds = new JsonArray();
    var bodies = new ArrayList<Body>();
    for (int i = 0; i < c.players; i++) bodies.add(body(level, new double[]{8.5, 65, 8.5}, false));
    var trace = new JsonArray();
    for (var step : c.steps) {
      var p = bodies.get((int) step[1]);
      switch ((String) step[0]) {
        case "effect" -> p.addEffect(new MobEffectInstance(BuiltInRegistries.MOB_EFFECT.get((int) step[2]).orElseThrow(),
            (int) step[3], (int) step[4], false, ((int) step[5] & 2) != 0, ((int) step[5] & 4) != 0));
        case "tick" -> p.advance();
        case "move" -> { var to = (double[]) step[2]; NaturalSpawnOracle.place(p, EntityTypes.PLAYER, to[0], to[1], to[2]); }
        case "spectator" -> p.spectator = (boolean) step[2];
        case "start" -> { for (var raid : raids(level)) NaturalSpawnOracle.field(Raid.class, "started").setBoolean(raid, true); }
        default -> throw new IllegalArgumentException((String) step[0]);
      }
      var row = new JsonObject();
      var effects = new JsonArray();
      for (var e : p.getActiveEffects()) { var a = new JsonArray(); a.add(id(e.getEffect())); a.add(StatusEffectOracle.state(e)); effects.add(a); }
      row.add("effects", effects);
      row.add("events", p.events); p.events = new JsonArray();
      row.add("sounds", level.sounds); level.sounds = new JsonArray();
      var pos = p.getRaidOmenPosition();
      row.add("position", pos == null ? JsonNull.INSTANCE : ints(pos.getX(), pos.getY(), pos.getZ()));
      var rs = new JsonArray();
      for (var raid : raids(level)) {
        var r = new JsonArray(); var at = raid.getCenter();
        r.add(ints(at.getX(), at.getY(), at.getZ())); r.add(raid.getRaidOmenLevel()); r.add(raid.isStarted()); r.add(raid.isActive());
        rs.add(r);
      }
      row.add("raids", rs);
      trace.add(row);
    }
    var o = new JsonObject();
    o.addProperty("name", c.name); o.addProperty("difficulty", c.difficulty);
    o.addProperty("bell_state", Block.getId(Blocks.BELL.defaultBlockState()));
    var bells = new JsonArray(); for (int[] b : c.bells) bells.add(ints(b[0], b[1], b[2])); o.add("bells", bells);
    o.addProperty("players", c.players);
    var steps = new JsonArray();
    for (var s : c.steps) {
      var a = new JsonArray();
      for (var v : s) {
        if (v instanceof String str) a.add(str);
        else if (v instanceof Integer n) a.add(n);
        else if (v instanceof Boolean f) a.add(f);
        else if (v instanceof double[] d) { var xs = new JsonArray(); for (double x : d) xs.add(x); a.add(xs); }
      }
      steps.add(a);
    }
    o.add("steps", steps); o.add("trace", trace);
    return o;
  }

  /** The raids in id order (`Raids` keeps them by id). */
  static List<Raid> raids(Probe level) throws Exception {
    @SuppressWarnings("unchecked")
    var map = (Map<Integer, Raid>) NaturalSpawnOracle.field(Raids.class, "raidMap").get(raidsOf(level));
    return new TreeMap<>(map).values().stream().toList();
  }

  static JsonArray ints(int... v) { var a = new JsonArray(); for (int x : v) a.add(x); return a; }

  static List<Object[]> steps(Object[]... s) { return new ArrayList<>(Arrays.asList(s)); }

  static Object[] tick(int player) { return new Object[]{"tick", player}; }

  static void ticks(List<Object[]> steps, int player, int n) { for (int i = 0; i < n; i++) steps.add(tick(player)); }

  static void fixtures(Path out) throws Exception {
    int bad = id(net.minecraft.world.effect.MobEffects.BAD_OMEN), raidOmen = id(net.minecraft.world.effect.MobEffects.RAID_OMEN);
    // The ominous bottle's Bad Omen: 120000 ticks, no particles, its icon.
    java.util.function.BiFunction<Integer, Integer, Object[]> omen = (player, amplifier) -> new Object[]{"effect", player, bad, 120_000, amplifier, 4};
    var village = List.of(new int[]{11, 65, 8});
    var cases = new ArrayList<Case>();
    for (int amplifier : new int[]{0, 3}) {
      var s = steps(omen.apply(0, amplifier)); ticks(s, 0, 3);
      cases.add(new Case("omen_in_village_" + amplifier, 2, village, 1, s));
      var o = steps(omen.apply(0, amplifier)); ticks(o, 0, 3);
      // The nearest claimed bell two sections away: no village.
      cases.add(new Case("omen_outside_" + amplifier, 2, List.of(new int[]{40, 65, 8}), 1, o));
    }
    var peaceful = steps(omen.apply(0, 1)); ticks(peaceful, 0, 2);
    cases.add(new Case("omen_peaceful", 0, village, 1, peaceful));
    var spectator = steps(new Object[]{"spectator", 0, true}, omen.apply(0, 1)); ticks(spectator, 0, 2);
    spectator.add(new Object[]{"spectator", 0, false}); ticks(spectator, 0, 2);
    cases.add(new Case("omen_spectator", 3, village, 1, spectator));
    // Raid Omen's 600 ticks to the raid, at the mean of three claimed bells.
    var bells = List.of(new int[]{11, 65, 8}, new int[]{4, 66, 20}, new int[]{-9, 65, 3});
    var start = steps(omen.apply(0, 2)); ticks(start, 0, 602);
    cases.add(new Case("omen_starts_raid", 3, bells, 1, start));
    // A second player's omen raises an unstarted raid; a third raises a
    // started one to 5; at 5 a fourth's Bad Omen stays.
    var extend = steps(omen.apply(0, 0)); ticks(extend, 0, 602);
    extend.add(omen.apply(1, 1)); ticks(extend, 1, 602);
    extend.add(new Object[]{"start", 0});
    extend.add(omen.apply(2, 2)); ticks(extend, 2, 602);
    extend.add(omen.apply(3, 0)); ticks(extend, 3, 3);
    cases.add(new Case("omen_extends_raid", 2, bells, 4, extend));
    // Walking out of the village before Raid Omen ends: the raid starts at
    // the kept position all the same.
    var away = steps(omen.apply(0, 1)); ticks(away, 0, 2);
    away.add(new Object[]{"move", 0, new double[]{120.5, 65, 8.5}}); ticks(away, 0, 600);
    cases.add(new Case("omen_moved_away", 2, village, 1, away));
    // Raid Omen given while one runs: Bad Omen refreshes it, and goes.
    var again = steps(new Object[]{"effect", 0, raidOmen, 300, 1, 6}, omen.apply(0, 1)); ticks(again, 0, 3);
    cases.add(new Case("omen_refreshes", 2, village, 1, again));
    var all = new JsonArray();
    int rows = 0;
    for (var c : cases) { var o = run(c); rows += o.getAsJsonArray("trace").size(); all.add(o); }
    var o = new JsonObject(); o.add("cases", all);
    Files.writeString(out, o.toString());
    System.out.println("PASS: " + all.size() + " vanilla omen cases, " + rows + " steps.");
  }

  public static void main(String[] args) throws Exception {
    net.minecraft.SharedConstants.tryDetectVersion();
    net.minecraft.server.Bootstrap.bootStrap();
    StatusEffectOracle.hidden = MobEffectInstance.class.getDeclaredField("hiddenEffect");
    StatusEffectOracle.hidden.setAccessible(true);
    NaturalSpawnOracle.unsafe = (sun.misc.Unsafe) NaturalSpawnOracle.field(sun.misc.Unsafe.class, "theUnsafe").get(null);
    NaturalSpawnOracle.registries = WorldgenFactsOracle.loadRegistries(List.of());
    switch (args[0]) {
      case "fixtures" -> fixtures(Path.of(args[1]));
      default -> throw new IllegalArgumentException(args[0]);
    }
  }
}
