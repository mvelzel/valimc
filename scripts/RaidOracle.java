import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import java.util.function.Predicate;
import net.minecraft.core.*;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.core.registries.Registries;
import net.minecraft.nbt.CompoundTag;
import net.minecraft.nbt.NbtAccounter;
import net.minecraft.nbt.NbtIo;
import net.minecraft.nbt.NbtOps;
import net.minecraft.network.chat.Component;
import net.minecraft.network.chat.contents.TranslatableContents;
import net.minecraft.network.protocol.Packet;
import net.minecraft.network.protocol.game.ClientboundBossEventPacket;
import net.minecraft.network.protocol.game.ClientboundSoundPacket;
import net.minecraft.server.level.ServerPlayer;
import net.minecraft.server.network.ServerGamePacketListenerImpl;
import net.minecraft.world.BossEvent;
import net.minecraft.world.Difficulty;
import net.minecraft.world.DifficultyInstance;
import net.minecraft.world.damagesource.DamageSource;
import net.minecraft.world.damagesource.DamageTypes;
import net.minecraft.world.effect.MobEffectInstance;
import net.minecraft.world.effect.MobEffects;
import net.minecraft.world.entity.Entity;
import net.minecraft.world.entity.EntityType;
import net.minecraft.world.entity.EntityTypes;
import net.minecraft.world.entity.EquipmentSlot;
import net.minecraft.world.entity.LivingEntity;
import net.minecraft.world.entity.ai.village.poi.PoiTypes;
import net.minecraft.world.entity.raid.Raid;
import net.minecraft.world.entity.raid.Raider;
import net.minecraft.world.entity.raid.Raids;
import net.minecraft.world.level.Level;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.gamerules.GameRules;
import net.minecraft.world.level.levelgen.LegacyRandomSource;

/**
 * Vanilla raids (VMC-044e1, stage `raids`). `cases OUT`: per scene a real
 * `Raids` with one `Raid` made at the village's centre, ticked as the level
 * ticks it, on a stone floor of radius 128 round a village of job sites and a
 * bell whose tickets are taken (occupied POIs in vanilla's `PoiManager`).
 * Vanilla's randoms are unseeded: the raid's is replaced after construction
 * by a legacy random of the case's seed, and the raider types' factories are
 * wrapped so each new raider's random and the level random its
 * `finalizeSpawn` draws from are seeded from a fixed sequence, a ravager's
 * rider (VMC-044e4) among them.
 * Raiders do not tick (their raid goals are VMC-044e3's): each is killed by
 * the scene's first player a fixed number of steps after its wave spawned,
 * one every few steps, as `Raider.die` would (its raid's part, without the
 * loot). A step is that kill phase, then `Raids.tick`; the trace keeps per
 * step the raid's saved fields and its unsaved ones (celebration ticks, the
 * cached spawn position), the bar's state, every boss-bar and sound packet
 * each player got, the spawns (type, position, wave, leader, the seeds and
 * then the equipment, health and seeds after, and the raider a rider rides),
 * the kills and the effects the heroes got.
 *
 * The same output's `bells` (VMC-044e5): a bell's block entity rung over
 * raiders standing still at set distances, ticked as the level ticks it
 * (the ring's block event, then `serverTick`): per tick its counters, the
 * raiders it cached, its resonance sound and each raider's Glowing.
 *
 * `codec IN`: `Raids.TYPE`'s codec decodes ValiMC's exported `raids.dat`
 * (`{data, DataVersion}`, gzip) and re-encodes the same compound.
 */
public class RaidOracle {
  static final int CAP = 7000;

  /** A connection that keeps what it was sent. */
  static class Conn extends ServerGamePacketListenerImpl {
    int player; List<JsonArray> packets;
    private Conn() { super(null, null, null, null); }
    public void send(Packet<?> packet) {
      if (packet instanceof ClientboundBossEventPacket boss) {
        boss.dispatch(new ClientboundBossEventPacket.Handler() {
          public void add(UUID id, Component name, float progress, BossEvent.BossBarColor c, BossEvent.BossBarOverlay o, boolean d, boolean m, boolean f) {
            var a = row("add"); a.add(nameOf(name)); a.add(Float.floatToRawIntBits(progress)); a.add(c.ordinal()); a.add(o.ordinal()); packets.add(a);
          }
          public void remove(UUID id) { packets.add(row("remove")); }
          public void updateProgress(UUID id, float progress) { var a = row("progress"); a.add(Float.floatToRawIntBits(progress)); packets.add(a); }
          public void updateName(UUID id, Component name) { var a = row("name"); a.add(nameOf(name)); packets.add(a); }
          public void updateStyle(UUID id, BossEvent.BossBarColor c, BossEvent.BossBarOverlay o) { packets.add(row("style")); }
          public void updateProperties(UUID id, boolean d, boolean m, boolean f) { packets.add(row("properties")); }
        });
      } else if (packet instanceof ClientboundSoundPacket s) {
        var a = row("sound");
        try {
          a.add(BuiltInRegistries.SOUND_EVENT.getKey(s.getSound().value()) == null
              ? s.getSound().value().location().toString() : BuiltInRegistries.SOUND_EVENT.getKey(s.getSound().value()).toString());
          a.add(s.getSource().getName());
          for (var f : List.of("x", "y", "z")) a.add(NaturalSpawnOracle.field(ClientboundSoundPacket.class, f).getInt(s));
        } catch (Exception e) { throw new RuntimeException(e); }
        a.add(Float.floatToRawIntBits(s.getVolume())); a.add(Float.floatToRawIntBits(s.getPitch())); a.add(s.getSeed());
        packets.add(a);
      } else {
        packets.add(row(packet.getClass().getSimpleName()));
      }
    }
    JsonArray row(String op) { var a = new JsonArray(); a.add(player); a.add(op); return a; }
  }

  /** A scene's player: alive, never hurt, recording the effects it gets. */
  static class Hero extends ServerPlayer {
    boolean spectator; int index; List<JsonArray> effects;
    private Hero() { super(null, null, null, null); }
    public boolean isSpectator() { return spectator; }
    public boolean isCreative() { return false; }
    public boolean isAlive() { return true; }
    public boolean addEffect(MobEffectInstance e, Entity source) {
      var a = new JsonArray(); a.add(index);
      a.add(BuiltInRegistries.MOB_EFFECT.getKey(e.getEffect().value()).toString());
      a.add(e.getDuration()); a.add(e.getAmplifier()); a.add(e.isAmbient()); a.add(e.isVisible()); a.add(e.showIcon());
      effects.add(a);
      return true;
    }
    public void awardStat(net.minecraft.stats.Stat<?> stat, int n) {}
  }

  /** The patrol probe with raids, entity ticking everywhere, its own players and a fixed local difficulty. */
  static class RaidProbe extends PatrolOracle.Probe {
    List<Hero> heroes = new ArrayList<>();
    float moon; long inhabited;
    public DifficultyInstance getCurrentDifficultyAt(BlockPos p) { return new DifficultyInstance(getDifficulty(), clock, inhabited, moon); }
    public boolean isPositionEntityTicking(BlockPos p) { return true; }
    public List<ServerPlayer> players() { return List.copyOf(heroes); }
    public List<ServerPlayer> getPlayers(Predicate<? super ServerPlayer> test) {
      var out = new ArrayList<ServerPlayer>();
      for (var h : heroes) if (test.test(h)) out.add(h);
      return out;
    }
    public Entity getEntity(UUID uuid) {
      for (var h : heroes) if (h.getUUID().equals(uuid)) return h;
      for (var e : entities) if (e.getUUID().equals(uuid)) return e;
      return null;
    }
  }

  static JsonElement nameOf(Component c) {
    if (c.getContents() instanceof TranslatableContents t) {
      switch (t.getKey()) {
        case "event.minecraft.raid.victory.full": return new JsonPrimitive("victory");
        case "event.minecraft.raid.defeat.full": return new JsonPrimitive("defeat");
        case "event.minecraft.raid":
          if (c.getSiblings().isEmpty()) return new JsonPrimitive("raid");
          var last = c.getSiblings().get(c.getSiblings().size() - 1);
          if (last.getContents() instanceof TranslatableContents r && r.getKey().equals("event.minecraft.raid.raiders_remaining")) {
            var a = new JsonArray(); a.add("remaining"); a.add(((Number) r.getArgs()[0]).intValue()); return a;
          }
      }
    }
    return new JsonPrimitive("other:" + c.getString());
  }

  /** A case: its scene, raid and the changes made to it on the way. */
  static class Case {
    final NaturalSpawnOracle.Scene scene; final String name;
    int[] center = {0, 65, 0};
    int omen = 1, killDelay = 25, killStep = 3;
    long seed, clock = 1_200_000L, inhabited = 360_000L, ticksActive = 0; float moon = 0.75f;
    List<int[]> pois = new ArrayList<>();
    /** Steps at which: the village's POIs are released, the difficulty turns peaceful, the rule turns off. */
    int releaseAfterWave = -1, peacefulAt = -1, ruleOffAt = -1;
    Case(String name, int difficulty, long seed) {
      this.name = name; this.seed = seed;
      scene = new NaturalSpawnOracle.Scene(name, "minecraft:overworld", "minecraft:plains");
      scene.difficulty = difficulty;
    }
  }

  static NaturalSpawnOracle.Scene village(Case c, int radius) { return village(c, radius, Blocks.STONE); }

  static NaturalSpawnOracle.Scene village(Case c, int radius, net.minecraft.world.level.block.Block floor) {
    var s = c.scene;
    s.fill(-radius, 56, -radius, radius, 64, radius, floor);
    poi(c, 0, 65, 0, Blocks.BELL);
    poi(c, 6, 65, 4, Blocks.COMPOSTER);
    poi(c, -5, 65, -6, Blocks.LECTERN);
    poi(c, 3, 65, -9, Blocks.BLAST_FURNACE);
    // The killer and the bar's player at the centre, a spectator in the
    // village (in the bar too: vanilla does not ask) and a player beyond
    // the raid's reach.
    s.player(0.5, 65, 2.5);
    s.spectator(10.5, 65, 10.5);
    s.player(100.5, 65, 0.5);
    return s;
  }

  static void poi(Case c, int x, int y, int z, net.minecraft.world.level.block.Block b) {
    c.scene.fill(x, y, z, x, y, z, b);
    c.pois.add(new int[]{x, y, z});
  }

  static JsonObject run(Case c) throws Exception {
    int difficulty = c.scene.difficulty;
    var level = NaturalSpawnOracle.probe(c.scene, RaidProbe.class);
    level.heroes = new ArrayList<>();
    level.clock = c.clock; level.inhabited = c.inhabited; level.moon = c.moon;
    level.poi = PatrolOracle.poiManager(level);
    var types = NaturalSpawnOracle.registries.lookupOrThrow(Registries.POINT_OF_INTEREST_TYPE);
    for (int[] p : c.pois) {
      var pos = new BlockPos(p[0], p[1], p[2]);
      var type = PoiTypes.forState(level.getBlockState(pos)).orElseThrow();
      level.poi.add(pos, type);
      if (level.poi.take(t -> true, (t, q) -> q.equals(pos), pos, 1).isEmpty()) throw new IllegalStateException("POI not claimed");
    }
    // The scene's players as heroes with connections.
    List<JsonArray> packets = new ArrayList<>(), effects = new ArrayList<>();
    for (int i = 0; i < c.scene.players.size(); i++) {
      var p = c.scene.players.get(i);
      var h = (Hero) NaturalSpawnOracle.unsafe.allocateInstance(Hero.class);
      h.spectator = p[3] != 0; h.index = i; h.effects = effects;
      NaturalSpawnOracle.field(Entity.class, "id").setInt(h, 9000 + i);
      // No advancement listens (Raid Win's trigger finds none).
      var advancements = NaturalSpawnOracle.unsafe.allocateInstance(net.minecraft.server.PlayerAdvancements.class);
      NaturalSpawnOracle.setFinal(net.minecraft.server.PlayerAdvancements.class, "activeTriggers", advancements, new HashMap<>());
      NaturalSpawnOracle.setFinal(ServerPlayer.class, "advancements", h, advancements);
      NaturalSpawnOracle.place(h, EntityTypes.PLAYER, p[0], p[1], p[2]);
      NaturalSpawnOracle.setFinal(Entity.class, "type", h, EntityTypes.PLAYER);
      NaturalSpawnOracle.setFinal(Entity.class, "level", h, level);
      var uuid = new UUID(0x7000_0000_0000_0000L, i + 1);
      NaturalSpawnOracle.setFinal(Entity.class, "uuid", h, uuid);
      NaturalSpawnOracle.setFinal(Entity.class, "stringUUID", h, uuid.toString());
      var conn = (Conn) NaturalSpawnOracle.unsafe.allocateInstance(Conn.class);
      conn.player = i; conn.packets = packets;
      h.connection = conn;
      level.heroes.add(h);
    }
    // The raids, with the case's raid at the centre.
    var raids = new Raids();
    NaturalSpawnOracle.setFinal(net.minecraft.server.level.ServerLevel.class, "raids", level, raids);
    var center = new BlockPos(c.center[0], c.center[1], c.center[2]);
    var raid = new Raid(center, level.getDifficulty());
    raid.setRaidOmenLevel(c.omen);
    NaturalSpawnOracle.setFinal(Raid.class, "random", raid, new LegacyRandomSource(c.seed));
    NaturalSpawnOracle.field(Raid.class, "ticksActive").setLong(raid, c.ticksActive);
    @SuppressWarnings("unchecked")
    var map = (it.unimi.dsi.fastutil.ints.Int2ObjectMap<Raid>) NaturalSpawnOracle.field(Raids.class, "raidMap").get(raids);
    map.put(1, raid);
    // Raiders, riders too: seeded randoms in creation order.
    var made = new ArrayList<Raider>();
    var seeds = new ArrayList<long[]>();
    var levelRandoms = new ArrayList<LegacyRandomSource>();
    var originals = new HashMap<EntityType<?>, Object>();
    var factory = EntityType.class.getDeclaredField("factory");
    for (var type : List.of(EntityTypes.VINDICATOR, EntityTypes.EVOKER, EntityTypes.PILLAGER, EntityTypes.WITCH, EntityTypes.RAVAGER)) {
      factory.setAccessible(true);
      @SuppressWarnings("unchecked")
      var original = (EntityType.EntityFactory<Entity>) factory.get(type);
      originals.put(type, original);
      EntityType.EntityFactory<Entity> wrapped = (t, l) -> {
        var e = original.create(t, l);
        int n = made.size();
        long mobSeed = c.seed * 1000 + 17 + n * 31L, levelSeed = c.seed * 1000 + 503 + n * 37L;
        e.getRandom().setSeed(mobSeed);
        level.finalizeRandom = new LegacyRandomSource(levelSeed);
        made.add((Raider) e);
        seeds.add(new long[]{mobSeed, levelSeed});
        levelRandoms.add((LegacyRandomSource) level.finalizeRandom);
        return e;
      };
      NaturalSpawnOracle.setFinal(EntityType.class, "factory", type, wrapped);
    }
    var killer = level.heroes.get(0);
    var damage = NaturalSpawnOracle.registries.lookupOrThrow(Registries.DAMAGE_TYPE).getOrThrow(DamageTypes.PLAYER_ATTACK);
    var steps = new JsonArray();
    var spawns = new JsonArray();
    var spawnStep = new HashMap<Integer, Integer>();
    int step = 0;
    try {
      while (step < CAP) {
        step++;
        packets.clear(); effects.clear();
        var kills = new JsonArray();
        boolean released = false;
        // The kill phase: each raider `killDelay` steps after its wave, one every `killStep`.
        for (int i = 0; i < made.size(); i++) {
          var r = made.get(i);
          if (!r.isAlive()) continue;
          int born = spawnStep.get(i), first = i;
          while (first > 0 && spawnStep.get(first - 1) == born) first--;
          if (step >= born + c.killDelay + (i - first) * c.killStep) {
            NaturalSpawnOracle.field(LivingEntity.class, "dead").setBoolean(r, true);
            r.die(new DamageSource(damage, killer));
            r.setHealth(0);
            r.setRemoved(Entity.RemovalReason.KILLED);
            kills.add(i);
          }
        }
        if (step == c.peacefulAt) c.scene.difficulty = 0;
        if (step == c.ruleOffAt) level.getGameRules().set(GameRules.RAIDS, false, null);
        int before = made.size();
        raids.tick(level);
        for (int i = before; i < made.size(); i++) {
          spawnStep.put(i, step);
          var r = made.get(i);
          var a = new JsonArray();
          a.add(i); a.add(step); a.add(NaturalSpawnOracle.id(r.getType()));
          a.add(NaturalSpawnOracle.bits(r.getX())); a.add(NaturalSpawnOracle.bits(r.getY())); a.add(NaturalSpawnOracle.bits(r.getZ()));
          a.add(r.getWave()); a.add(r.isPatrolLeader()); a.add(seeds.get(i)[0]); a.add(seeds.get(i)[1]);
          var equipment = new JsonObject();
          for (var slot : EquipmentSlot.values()) {
            var stack = r.getItemBySlot(slot);
            if (stack.isEmpty()) continue;
            var e = new JsonObject();
            e.addProperty("item", BuiltInRegistries.ITEM.getKey(stack.getItem()).toString());
            var ench = new JsonArray();
            for (var entry : stack.getEnchantments().entrySet()) {
              var pair = new JsonArray();
              pair.add(entry.getKey().unwrapKey().orElseThrow().identifier().toString()); pair.add(entry.getIntValue());
              ench.add(pair);
            }
            e.add("enchantments", ench);
            equipment.add(slot.getSerializedName(), e);
          }
          a.add(equipment);
          a.add(Float.floatToRawIntBits(r.getHealth()));
          a.add(NaturalSpawnOracle.seedOf(r.getRandom()));
          spawns.add(a);
        }
        // Level randoms are read after the step: nothing else draws on them.
        for (int i = before; i < made.size(); i++) {
          var a = spawns.get(i).getAsJsonArray();
          a.add(NaturalSpawnOracle.seedOf(levelRandoms.get(i)));
          var vehicle = made.get(i).getVehicle();
          a.add(vehicle == null ? -1 : made.indexOf(vehicle));
        }
        if (c.releaseAfterWave >= 0 && raid.getGroupsSpawned() == c.releaseAfterWave && c.releaseAfterWave > 0) {
          for (int[] p : c.pois) level.poi.release(new BlockPos(p[0], p[1], p[2]));
          c.releaseAfterWave = -1;
          released = true;
        }
        var row = new JsonObject();
        row.addProperty("step", step);
        row.addProperty("release", released);
        row.add("kills", kills);
        row.add("raid", fields(raid, raids));
        var ps = new JsonArray(); for (var p : packets) ps.add(p); row.add("packets", ps);
        var es = new JsonArray(); for (var e : effects) es.add(e); row.add("effects", es);
        row.addProperty("difficulty", c.scene.difficulty);
        row.addProperty("rule", level.getGameRules().get(GameRules.RAIDS));
        steps.add(row);
        if (raids.get(1) == null) break;
      }
    } finally {
      for (var e : originals.entrySet()) NaturalSpawnOracle.setFinal(EntityType.class, "factory", e.getKey(), e.getValue());
    }
    var o = c.scene.json();
    o.addProperty("difficulty", difficulty);
    o.addProperty("seed_raid", c.seed);
    o.add("center", NaturalSpawnOracle.JSON.toJsonTree(c.center));
    o.addProperty("omen", c.omen);
    o.addProperty("ticks_active", c.ticksActive);
    o.add("local", NaturalSpawnOracle.JSON.toJsonTree(new Object[]{c.clock, c.inhabited, Float.floatToRawIntBits(c.moon)}));
    o.add("pois", NaturalSpawnOracle.JSON.toJsonTree(c.pois));
    o.add("steps", steps);
    o.add("spawns", spawns);
    System.err.println(c.name + ": " + step + " steps, " + made.size() + " raiders, " + (raids.get(1) == null ? "stopped" : "still running"));
    return o;
  }

  /** The raid's saved fields, its unsaved ones and its bar, or null once it left `Raids`. */
  static JsonElement fields(Raid r, Raids raids) throws Exception {
    if (raids.get(1) == null) return JsonNull.INSTANCE;
    var o = new JsonObject();
    var f = (java.util.function.Function<String, Object>) n -> {
      try { return NaturalSpawnOracle.field(Raid.class, n).get(r); } catch (Exception e) { throw new RuntimeException(e); }
    };
    o.addProperty("started", (boolean) f.apply("started"));
    o.addProperty("active", (boolean) f.apply("active"));
    o.addProperty("ticks_active", (long) f.apply("ticksActive"));
    o.addProperty("omen_level", (int) f.apply("raidOmenLevel"));
    o.addProperty("groups_spawned", (int) f.apply("groupsSpawned"));
    o.addProperty("cooldown", (int) f.apply("raidCooldownTicks"));
    o.addProperty("post_raid", (int) f.apply("postRaidTicks"));
    o.addProperty("total_health", Float.floatToRawIntBits((float) f.apply("totalHealth")));
    o.addProperty("groups", (int) f.apply("numGroups"));
    o.addProperty("status", ((net.minecraft.util.StringRepresentable) f.apply("status")).getSerializedName());
    var c = (BlockPos) f.apply("center");
    o.add("center", NaturalSpawnOracle.JSON.toJsonTree(new int[]{c.getX(), c.getY(), c.getZ()}));
    var heroes = new JsonArray();
    for (var u : (Set<?>) f.apply("heroesOfTheVillage")) heroes.add(u.toString());
    o.add("heroes", heroes);
    o.addProperty("celebration", (int) f.apply("celebrationTicks"));
    var pos = (Optional<?>) f.apply("waveSpawnPos");
    o.add("spawn_pos", pos.isEmpty() ? JsonNull.INSTANCE
        : NaturalSpawnOracle.JSON.toJsonTree(new int[]{((BlockPos) pos.get()).getX(), ((BlockPos) pos.get()).getY(), ((BlockPos) pos.get()).getZ()}));
    var bar = (net.minecraft.server.level.ServerBossEvent) f.apply("raidEvent");
    var b = new JsonObject();
    b.addProperty("visible", bar.isVisible());
    b.addProperty("progress", Float.floatToRawIntBits(bar.getProgress()));
    b.add("name", nameOf(bar.getName()));
    var players = new JsonArray();
    for (var p : bar.getPlayers()) players.add(((Hero) p).index);
    b.add("players", players);
    o.add("bar", b);
    o.addProperty("alive", r.getTotalRaidersAlive());
    return o;
  }

  /** A raid probe whose game time a bell scene sets, recording the sounds played at a position. */
  static class BellProbe extends RaidProbe {
    long time; List<JsonArray> played;
    public long getGameTime() { return time; }
    public void playSound(Entity except, double x, double y, double z, net.minecraft.sounds.SoundEvent sound,
        net.minecraft.sounds.SoundSource source, float volume, float pitch) {
      var a = new JsonArray(); a.add(sound.location().toString()); a.add(source.getName());
      a.add(x); a.add(y); a.add(z); a.add(Float.floatToRawIntBits(volume)); a.add(Float.floatToRawIntBits(pitch));
      played.add(a);
    }
  }

  /** A mob of a bell scene, standing at (x, y, z). */
  record Standing(EntityType<?> type, double x, double y, double z) {}

  /**
   * A bell at (0, 65, 0) rung (block event 1) at each step of `rings`, then
   * ticked, for `ticks` steps, with `mobs` standing around it.
   */
  static JsonObject bell(String name, List<Standing> mobs, int[] rings, int ticks) throws Exception {
    var scene = new NaturalSpawnOracle.Scene(name, "minecraft:overworld", "minecraft:plains");
    scene.difficulty = 2;
    var level = NaturalSpawnOracle.probe(scene, BellProbe.class);
    level.heroes = new ArrayList<>(); level.played = new ArrayList<>();
    level.finalizeRandom = new LegacyRandomSource(1L);
    var pos = new BlockPos(0, 65, 0);
    var state = Blocks.BELL.defaultBlockState();
    var bell = new net.minecraft.world.level.block.entity.BellBlockEntity(pos, state);
    bell.setLevel(level);
    var made = new ArrayList<LivingEntity>();
    for (var m : mobs) {
      var e = (LivingEntity) m.type.create(level, net.minecraft.world.entity.EntitySpawnReason.EVENT);
      e.snapTo(m.x, m.y, m.z, 0, 0);
      level.addFreshEntity(e);
      made.add(e);
    }
    var be = net.minecraft.world.level.block.entity.BellBlockEntity.class;
    var resonating = NaturalSpawnOracle.field(be, "resonating");
    var resonationTicks = NaturalSpawnOracle.field(be, "resonationTicks");
    var nearby = NaturalSpawnOracle.field(be, "nearbyEntities");
    var steps = new JsonArray();
    for (int t = 1; t <= ticks; t++) {
      level.time = 1000 + t; level.played.clear();
      for (int r : rings) if (r == t) bell.triggerEvent(1, net.minecraft.core.Direction.NORTH.get3DDataValue());
      net.minecraft.world.level.block.entity.BellBlockEntity.serverTick(level, pos, state, bell);
      var row = new JsonObject();
      row.addProperty("ticks", bell.ticks);
      row.addProperty("shaking", bell.shaking);
      row.addProperty("resonating", resonating.getBoolean(bell));
      row.addProperty("resonation_ticks", resonationTicks.getInt(bell));
      var cached = (List<?>) nearby.get(bell);
      if (cached == null) row.add("nearby", JsonNull.INSTANCE);
      else {
        var ids = new ArrayList<Integer>();
        for (var e : cached) ids.add(made.indexOf(e));
        Collections.sort(ids);
        row.add("nearby", NaturalSpawnOracle.JSON.toJsonTree(ids));
      }
      var sounds = new JsonArray(); level.played.forEach(sounds::add); row.add("sounds", sounds);
      var glowing = new JsonArray();
      for (var e : made) {
        var g = e.getEffect(MobEffects.GLOWING);
        if (g == null) { glowing.add(JsonNull.INSTANCE); continue; }
        var a = new JsonArray();
        a.add(g.getDuration()); a.add(g.getAmplifier()); a.add(g.isAmbient()); a.add(g.isVisible()); a.add(g.showIcon());
        glowing.add(a);
      }
      row.add("glowing", glowing);
      steps.add(row);
    }
    var o = new JsonObject();
    o.addProperty("name", name);
    o.add("bell", NaturalSpawnOracle.JSON.toJsonTree(new int[]{pos.getX(), pos.getY(), pos.getZ()}));
    o.add("rings", NaturalSpawnOracle.JSON.toJsonTree(rings));
    var ms = new JsonArray();
    for (var m : mobs) {
      var a = new JsonArray(); a.add(NaturalSpawnOracle.id(m.type)); a.add(m.x); a.add(m.y); a.add(m.z); ms.add(a);
    }
    o.add("mobs", ms);
    o.add("steps", steps);
    return o;
  }

  /**
   * VMC-044e5's bell scenes: raiders at 20, 40, 49.5 (inside the search box,
   * beyond the glow) and 60 blocks; none within 32 but a zombie (no
   * resonance); and a second ring during the first's resonance.
   */
  static JsonArray bells() throws Exception {
    var out = new JsonArray();
    var around = List.of(new Standing(EntityTypes.PILLAGER, 20.5, 65, 0.5), new Standing(EntityTypes.VINDICATOR, 0.5, 65, -39.5),
        new Standing(EntityTypes.EVOKER, 35.5, 65, 35.5), new Standing(EntityTypes.WITCH, 60.5, 65, 0.5));
    out.add(bell("bell_resonance", around, new int[]{1}, 110));
    out.add(bell("bell_resonance_none", List.of(new Standing(EntityTypes.ZOMBIE, 10.5, 65, 0.5),
        new Standing(EntityTypes.VINDICATOR, 0.5, 65, -39.5)), new int[]{1}, 60));
    out.add(bell("bell_resonance_rerung", List.of(new Standing(EntityTypes.RAVAGER, -30.5, 66, 0.5),
        new Standing(EntityTypes.PILLAGER, 0.5, 70, 44.5)), new int[]{1, 20, 90}, 160));
    return out;
  }

  static List<Case> cases() {
    var out = new ArrayList<Case>();
    // Every wave by difficulty at omen level 1, then victory and the hero's effect.
    for (var d : new int[][]{{1, 11}, {2, 12}, {3, 13}}) {
      var c = new Case(new String[]{"", "raid_easy", "raid_normal", "raid_hard"}[d[0]], d[0], d[1]);
      village(c, 128);
      out.add(c);
    }
    // The bonus wave and the enchant odds: normal at level 3, hard at level 5.
    var bonus = new Case("raid_bonus", 2, 21);
    bonus.omen = 3; village(bonus, 128); out.add(bonus);
    var top = new Case("raid_bonus_hard", 3, 22);
    top.omen = 5; top.killDelay = 41; village(top, 128); out.add(top);
    // The village's POIs released after wave 1: a loss, its bar and celebration.
    var loss = new Case("raid_loss", 2, 31);
    loss.releaseAfterWave = 1; village(loss, 128); out.add(loss);
    // The centre two sections from the village moves to its nearest village section.
    var moves = new Case("raid_center_moves", 1, 41);
    moves.center = new int[]{40, 65, 8}; village(moves, 128); out.add(moves);
    // No surface a ravager may spawn on (glass): six failed spawns stop the raid.
    var fail = new Case("raid_spawn_fail", 2, 51);
    village(fail, 128, Blocks.GLASS); out.add(fail);
    // Near the timeout; peaceful and the rule turned off mid-cooldown.
    var timeout = new Case("raid_timeout", 2, 61);
    timeout.ticksActive = 47_990L; village(timeout, 128); out.add(timeout);
    var peaceful = new Case("raid_peaceful", 2, 71);
    peaceful.peacefulAt = 150; village(peaceful, 128); out.add(peaceful);
    var off = new Case("raid_rule_off", 2, 81);
    off.ruleOffAt = 150; village(off, 128); out.add(off);
    return out;
  }

  static void cases(Path out) throws Exception {
    var all = new JsonArray();
    for (var c : cases()) all.add(run(c));
    var o = new JsonObject(); o.add("cases", all);
    o.add("bells", bells());
    Files.writeString(out, o.toString());
    System.out.println("PASS: " + all.size() + " vanilla raid traces (easy, normal, hard, bonus waves, a loss, a moved centre, failed spawns, timeout, peaceful, rule off).");
  }

  /** Vanilla's codec reads ValiMC's exported raids and writes the same compound. */
  static void codec(Path in) throws Exception {
    var root = NbtIo.readCompressed(in, NbtAccounter.unlimitedHeap());
    var data = root.getCompound("data").orElseThrow();
    var raids = Raids.CODEC.parse(NbtOps.INSTANCE, data).getOrThrow();
    var again = (CompoundTag) Raids.CODEC.encodeStart(NbtOps.INSTANCE, raids).getOrThrow();
    if (!again.equals(data)) throw new IllegalStateException("re-encoded " + again + ", ValiMC wrote " + data);
    if (root.getInt("DataVersion").orElse(0) != net.minecraft.SharedConstants.getCurrentVersion().dataVersion().version())
      throw new IllegalStateException("DataVersion " + root.get("DataVersion"));
    int n = data.getList("raids").map(l -> l.size()).orElse(0);
    if (n == 0) throw new IllegalStateException("no raids exported");
    System.out.println("PASS: vanilla's Raids codec reads ValiMC's exported raids (" + n + ") and writes them back equal.");
  }

  public static void main(String[] args) throws Exception {
    net.minecraft.SharedConstants.tryDetectVersion();
    net.minecraft.server.Bootstrap.bootStrap();
    NaturalSpawnOracle.unsafe = (sun.misc.Unsafe) NaturalSpawnOracle.field(sun.misc.Unsafe.class, "theUnsafe").get(null);
    switch (args[0]) {
      case "cases" -> {
        NaturalSpawnOracle.registries = WorldgenFactsOracle.loadRegistries(List.of());
        cases(Path.of(args[1]));
      }
      case "codec" -> codec(Path.of(args[1]));
      default -> throw new IllegalArgumentException(args[0]);
    }
  }
}
