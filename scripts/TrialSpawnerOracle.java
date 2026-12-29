import com.google.gson.*;
import com.mojang.serialization.JsonOps;
import java.nio.file.*;
import java.util.*;
import java.util.function.Predicate;
import java.util.stream.Stream;
import net.minecraft.core.*;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.core.registries.Registries;
import net.minecraft.nbt.*;
import net.minecraft.resources.Identifier;
import net.minecraft.resources.RegistryDataLoader;
import net.minecraft.server.*;
import net.minecraft.server.level.ServerPlayer;
import net.minecraft.sounds.SoundEvent;
import net.minecraft.sounds.SoundSource;
import net.minecraft.util.ProblemReporter;
import net.minecraft.util.RandomSource;
import net.minecraft.world.effect.MobEffect;
import net.minecraft.world.effect.MobEffectInstance;
import net.minecraft.world.effect.MobEffects;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.item.ItemEntity;
import net.minecraft.world.item.ItemStack;
import net.minecraft.world.item.component.TypedEntityData;
import net.minecraft.world.level.Level;
import net.minecraft.world.level.SpawnData;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.block.TrialSpawnerBlock;
import net.minecraft.world.level.block.entity.TrialSpawnerBlockEntity;
import net.minecraft.world.level.block.entity.trialspawner.*;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.gamerules.GameRules;
import net.minecraft.world.level.levelgen.LegacyRandomSource;
import net.minecraft.world.level.levelgen.XoroshiroRandomSource;
import net.minecraft.world.level.storage.TagValueInput;
import net.minecraft.world.phys.Vec3;

/**
 * Vanilla's trial spawners (VMC-034u).
 *
 * `facts OUT`: the default configuration and every one of the registry `trial_spawner`, each field
 * written out, its spawn potentials as SNBT as a spawner saves them, and a spawner's own defaults.
 *
 * `cases OUT`: a real `TrialSpawnerBlockEntity` in a scene of `NaturalSpawnOracle`'s probe level,
 * ticked as its block does, with players that come, leave and change and mobs that die by a script.
 * The level's random is seeded and shared by all, as in vanilla. Per tick the trace keeps what the
 * script changed before it, what the spawner did in order (blocks, level events, sounds, block entity
 * updates, effects, spawns with the random after them, item spawners, thrown items), the random after
 * the tick and, where it changed, the block entity as saved and as sent. And item spawners from above
 * with every item that is shot, and some that are not: at which tick each tells and lets go, and what.
 */
public class TrialSpawnerOracle {
  static ReloadableServerRegistries.Holder reloadable;

  // ---------------------------------------------------------------- facts

  static JsonArray weighted(net.minecraft.util.random.WeightedList<?> list) {
    var out = new JsonArray();
    for (var w : list.unwrap()) {
      var a = new JsonArray();
      if (w.value() instanceof SpawnData d) {
        a.add(SpawnData.CODEC.encodeStart(NbtOps.INSTANCE, d).getOrThrow().toString());
      } else {
        a.add(((net.minecraft.resources.ResourceKey<?>) w.value()).identifier().toString());
      }
      a.add(w.weight());
      out.add(a);
    }
    return out;
  }

  static JsonObject config(TrialSpawnerConfig c) {
    var o = new JsonObject();
    o.addProperty("spawn_range", c.spawnRange());
    o.addProperty("total_mobs", c.totalMobs());
    o.addProperty("simultaneous_mobs", c.simultaneousMobs());
    o.addProperty("total_mobs_added_per_player", c.totalMobsAddedPerPlayer());
    o.addProperty("simultaneous_mobs_added_per_player", c.simultaneousMobsAddedPerPlayer());
    o.addProperty("ticks_between_spawn", c.ticksBetweenSpawn());
    o.addProperty("ticks_between_item_spawners", c.ticksBetweenItemSpawners());
    o.add("spawn_potentials", weighted(c.spawnPotentialsDefinition()));
    o.add("loot_tables_to_eject", weighted(c.lootTablesToEject()));
    o.addProperty("items_to_drop_when_ominous", c.itemsToDropWhenOminous().identifier().toString());
    return o;
  }

  static void facts(Path out) throws Exception {
    var root = new JsonObject();
    root.addProperty("version", Pin.VERSION);
    root.addProperty("target_cooldown_length", TrialSpawner.FullConfig.DEFAULT.targetCooldownLength());
    root.addProperty("required_player_range", TrialSpawner.FullConfig.DEFAULT.requiredPlayerRange());
    root.add("default", config(TrialSpawnerConfig.DEFAULT));
    var configs = new TreeMap<String, JsonObject>();
    NaturalSpawnOracle.registries.lookupOrThrow(Registries.TRIAL_SPAWNER_CONFIG).listElements()
        .forEach(h -> configs.put(h.key().identifier().toString(), config(h.value())));
    var all = new JsonObject();
    configs.forEach(all::add);
    root.add("configs", all);
    Files.writeString(out, new GsonBuilder().setPrettyPrinting().disableHtmlEscaping().create().toJson(root) + "\n");
    System.out.println("PASS: " + configs.size() + " trial spawner configurations");
  }

  // ---------------------------------------------------------------- the scene

  static class Server extends net.minecraft.server.dedicated.DedicatedServer {
    Map<String, RandomSource> sequences; JsonObject starts; long seed; net.minecraft.util.debug.ServerDebugSubscribers subscribers;
    Server() { super(null, null, null, null, Optional.empty(), null, null, null, null, null); }
    public net.minecraft.util.debug.ServerDebugSubscribers debugSubscribers() { return subscribers; }
    public ReloadableServerRegistries.Holder reloadableRegistries() { return reloadable; }
    public RandomSource getRandomSequence(Identifier id) {
      return sequences.computeIfAbsent(id.toString(), k -> {
        long lo = seed * 31 + k.hashCode(), hi = seed ^ 0x5DEECE66DL + k.length();
        var a = new JsonArray(); a.add(Long.toString(lo)); a.add(Long.toString(hi));
        starts.add(k, a);
        return new XoroshiroRandomSource(lo, hi);
      });
    }
  }

  /** A player where the script puts it, with the effects it gives. */
  static class Hero extends ServerPlayer {
    int index; boolean spectator, creative, away; Map<Holder<MobEffect>, MobEffectInstance> held; TrialProbe probe;
    Hero() { super(null, null, null, null); }
    public boolean isSpectator() { return spectator; }
    public boolean isCreative() { return creative; }
    public boolean isAlive() { return true; }
    public boolean hasEffect(Holder<MobEffect> e) { return held.containsKey(e); }
    public MobEffectInstance getEffect(Holder<MobEffect> e) { return held.get(e); }
    public boolean removeEffect(Holder<MobEffect> e) { return held.remove(e) != null; }
    public boolean addEffect(MobEffectInstance e, Entity source) {
      held.put(e.getEffect(), e);
      probe.note("effect", index, BuiltInRegistries.MOB_EFFECT.getKey(e.getEffect().value()).toString(), e.getDuration(), e.getAmplifier(),
          e.isAmbient(), e.isVisible(), e.showIcon());
      return true;
    }
    void at(double x, double y, double z) {
      try { NaturalSpawnOracle.place(this, EntityTypes.PLAYER, x, y, z); } catch (Exception e) { throw new RuntimeException(e); }
    }
    JsonArray row() {
      var a = new JsonArray();
      a.add(getUUID().toString()); a.add(getX()); a.add(getY()); a.add(getZ()); a.add(NaturalSpawnOracle.bits(getEyeY()));
      a.add(spectator || creative);
      var bad = held.get(MobEffects.BAD_OMEN);
      a.add(held.containsKey(MobEffects.TRIAL_OMEN) ? "trial" : bad != null ? "bad" : "none");
      a.add(bad == null ? 0 : bad.getAmplifier());
      return a;
    }
  }

  static class TrialProbe extends NaturalSpawnOracle.Probe {
    Server host; long clock; List<Hero> heroes; List<Mob> mobs; JsonArray actions; BlockPos at; BlockState block; TrialSpawnerBlockEntity spawner;
    public MinecraftServer getServer() { return host; }
    public long getGameTime() { return clock; }
    public BlockState getBlockState(BlockPos p) { return p.equals(at) ? block : super.getBlockState(p); }
    public boolean setBlockAndUpdate(BlockPos p, BlockState s) {
      if (!p.equals(at)) throw new IllegalStateException("a block at " + p);
      if (s == block) return false;
      block = s;
      spawner.setBlockState(s);
      note("block", s.getValue(TrialSpawnerBlock.STATE).getSerializedName(), s.getValue(TrialSpawnerBlock.OMINOUS));
      return true;
    }
    public void sendBlockUpdated(BlockPos p, BlockState a, BlockState b, int flags) { note("updated"); }
    public net.minecraft.world.level.chunk.LevelChunk getChunkAt(BlockPos p) { throw new IllegalStateException(); }
    public void blockEntityChanged(BlockPos p) {}
    public void updateNeighbourForOutputSignal(BlockPos p, net.minecraft.world.level.block.Block b) {}
    void note(Object... parts) {
      var a = new JsonArray();
      for (var p : parts) {
        switch (p) {
          case Integer i -> a.add(i);
          case Boolean b -> a.add(b);
          case Double d -> a.add(NaturalSpawnOracle.bits(d));
          case Long l -> a.add(Long.toString(l));
          case JsonElement e -> a.add(e);
          default -> a.add(p.toString());
        }
      }
      actions.add(a);
    }
    public void levelEvent(Entity source, int type, BlockPos p, int data) { note("event", type, p.getX(), p.getY(), p.getZ(), data); }
    public void playSound(Entity except, BlockPos p, SoundEvent s, SoundSource c, float volume, float pitch) {
      note("sound", BuiltInRegistries.SOUND_EVENT.getKey(s).toString(), c.getName(), p.getX(), p.getY(), p.getZ(), (double) volume, (double) pitch);
    }
    // What a spawner shoots its item with (`DispenseSound`), its volume and pitch drawn.
    public void playSeededSound(Entity e, double x, double y, double z, net.minecraft.core.Holder<SoundEvent> s, SoundSource c, float volume, float pitch, long seed) {
      note("sound", BuiltInRegistries.SOUND_EVENT.getKey(s.value()).toString(), c.getName(), x, y, z, (double) volume, (double) pitch);
    }
    public List<ServerPlayer> players() {
      return List.copyOf(heroes.stream().filter(h -> !h.away).toList());
    }
    public List<ServerPlayer> getPlayers(Predicate<? super ServerPlayer> test) {
      return players().stream().filter(test).toList();
    }
    public net.minecraft.world.entity.player.Player getPlayerByUUID(UUID id) {
      for (var h : players()) if (h.getUUID().equals(id)) return h;
      return null;
    }
    public Entity getEntity(UUID id) {
      for (var m : mobs) if (m.getUUID().equals(id) && !m.isRemoved()) return m;
      return null;
    }
    public boolean tryAddFreshEntityWithPassengers(Entity e) {
      var mob = (Mob) e;
      var at = mob.position();
      mob.ejectPassengers();
      if (mob.getVehicle() != null) mob.stopRiding();
      mob.setPosRaw(at.x, at.y, at.z);
      mob.setBoundingBox(mob.getType().getDimensions().makeBoundingBox(mob.position()));
      entities.add(mob);
      mobs.add(mob);
      var worn = new JsonArray();
      for (var slot : EquipmentSlot.values()) {
        var stack = mob.getItemBySlot(slot);
        var a = new JsonArray(); a.add(slot.getSerializedName());
        a.add(stack.isEmpty() ? JsonNull.INSTANCE : item(stack)); a.add((double) mob.getDropChances().byEquipment(slot));
        worn.add(a);
      }
      note("spawn", NaturalSpawnOracle.id(mob.getType()), mob.getUUID().toString(), mob.getX(), mob.getY(), mob.getZ(), (double) mob.getYRot(),
          mob.isPersistenceRequired(), mob.isBaby(), worn, state());
      return true;
    }
    // A player stands where a mob may want to.
    public List<Entity> getEntities(Entity except, net.minecraft.world.phys.AABB box, Predicate<? super Entity> test) {
      var out = super.getEntities(except, box, test);
      for (var h : heroes) if (!h.away) {
        h.blocksBuilding = true;
        h.setBoundingBox(EntityTypes.PLAYER.getDimensions().makeBoundingBox(h.position()));
        if (h.getBoundingBox().intersects(box) && test.test(h)) out.add(h);
      }
      return out;
    }
    // Riders and mounts `finalizeSpawn` makes are the families' part.
    public void addFreshEntityWithPassengers(Entity e) {}
    public boolean addFreshEntity(Entity e) {
      if (e instanceof OminousItemSpawner s) {
        try {
          note("item_spawner", s.getX(), s.getY(), s.getZ(), item(s.getItem()),
              (int) NaturalSpawnOracle.field(OminousItemSpawner.class, "spawnItemAfterTicks").getLong(s));
        } catch (Exception x) { throw new RuntimeException(x); }
      } else if (e instanceof ItemEntity i) {
        var v = i.getDeltaMovement();
        note("item", i.getX(), i.getY(), i.getZ(), v.x, v.y, v.z, item(i.getItem()));
      } else if (e instanceof net.minecraft.world.entity.projectile.Projectile p) {
        var v = p.getDeltaMovement();
        note("shot", BuiltInRegistries.ENTITY_TYPE.getKey(p.getType()).toString(), p.getX(), p.getY(), p.getZ(), v.x, v.y, v.z);
      }
      return true;
    }
    long state() {
      try { return NaturalSpawnOracle.seedOf(finalizeRandom); } catch (Exception e) { throw new RuntimeException(e); }
    }
  }

  static JsonElement item(ItemStack stack) {
    return ItemStack.CODEC.encodeStart(NaturalSpawnOracle.registries.createSerializationContext(JsonOps.INSTANCE), stack).getOrThrow();
  }

  // ---------------------------------------------------------------- the cases

  interface Script { void before(int tick, Run run) throws Exception; }

  static class Case {
    final NaturalSpawnOracle.Scene scene; String nbt; long seed; int ticks, killAfter = 25; long clock = 5000; Script script = (t, r) -> {};
    BlockPos at = new BlockPos(0, 65, 0); String state = "waiting_for_players";
    Case(String name, long seed, int ticks, String nbt) {
      this.seed = seed; this.ticks = ticks; this.nbt = nbt;
      scene = new NaturalSpawnOracle.Scene(name, "minecraft:overworld", "minecraft:plains");
    }
    Case script(Script s) { script = s; return this; }
    Case player(double x, double y, double z) { scene.player(x, y, z); return this; }
  }

  static class Run {
    TrialProbe level; TrialSpawnerBlockEntity spawner; JsonArray gone = new JsonArray(); boolean rule = true;
    Map<UUID, Integer> born = new HashMap<>();
    Hero hero(int i) { return level.heroes.get(i); }
    /** The mobs still there, oldest first. */
    List<Mob> living() { return level.mobs.stream().filter(m -> !m.isRemoved()).toList(); }
    void kill(Mob m) { m.setHealth(0); m.setRemoved(Entity.RemovalReason.KILLED); level.entities.remove(m); gone.add(m.getUUID().toString()); }
  }

  static CompoundTag parse(String snbt) throws Exception { return TagParser.parseCompoundFully(snbt); }

  static JsonObject run(Case c) throws Exception {
    var level = NaturalSpawnOracle.probe(c.scene, TrialProbe.class);
    var u = NaturalSpawnOracle.unsafe;
    var run = new Run(); run.level = level;
    level.heroes = new ArrayList<>(); level.mobs = new ArrayList<>(); level.actions = new JsonArray(); level.at = c.at; level.clock = c.clock;
    level.players = new ArrayList<>();
    var server = (Server) u.allocateInstance(Server.class);
    server.subscribers = level.server.subscribers; server.sequences = new HashMap<>(); server.starts = new JsonObject(); server.seed = c.seed;
    level.host = server;
    level.finalizeRandom = new LegacyRandomSource(c.seed);
    for (int i = 0; i < c.scene.players.size(); i++) {
      var p = c.scene.players.get(i);
      var h = (Hero) u.allocateInstance(Hero.class);
      h.index = i; h.held = new HashMap<>(); h.probe = level; h.spectator = p[3] != 0;
      h.at(p[0], p[1], p[2]);
      NaturalSpawnOracle.setFinal(Entity.class, "type", h, EntityTypes.PLAYER);
      NaturalSpawnOracle.setFinal(Entity.class, "level", h, level);
      NaturalSpawnOracle.field(Entity.class, "dimensions").set(h, EntityTypes.PLAYER.getDimensions());
      NaturalSpawnOracle.field(Entity.class, "eyeHeight").setFloat(h, EntityTypes.PLAYER.getDimensions().eyeHeight());
      var uuid = new UUID(0x7000_0000_0000_0000L + i * 977L, (i + 1) * 7919L);
      NaturalSpawnOracle.setFinal(Entity.class, "uuid", h, uuid);
      NaturalSpawnOracle.setFinal(Entity.class, "stringUUID", h, uuid.toString());
      level.heroes.add(h);
      level.players.add(null);
    }
    level.players.clear();
    level.block = Blocks.TRIAL_SPAWNER.defaultBlockState().setValue(TrialSpawnerBlock.STATE,
        Stream.of(TrialSpawnerState.values()).filter(s -> s.getSerializedName().equals(c.state)).findFirst().orElseThrow());
    var spawner = new TrialSpawnerBlockEntity(c.at, level.block);
    run.spawner = level.spawner = spawner;
    spawner.loadWithComponents(TagValueInput.create(ProblemReporter.DISCARDING, NaturalSpawnOracle.registries, parse(c.nbt)));
    spawner.setLevel(level);

    var ticks = new JsonArray();
    CompoundTag saved = null, sent = null;
    String players = null;
    for (int t = 0; t < c.ticks; t++) {
      level.clock++;
      run.gone = new JsonArray();
      if (c.killAfter >= 0)
        for (var m : run.living()) if (level.clock - run.born.get(m.getUUID()) >= c.killAfter) run.kill(m);
      level.actions = new JsonArray();
      c.script.before(t, run);
      // What an egg does before the tick, apart from what the tick does.
      var early = level.actions;
      level.actions = new JsonArray();
      var row = new JsonObject();
      var list = new JsonArray();
      for (var h : level.heroes) if (!h.away) list.add(h.row());
      if (!list.toString().equals(players)) { players = list.toString(); row.add("players", list); }
      if (!run.gone.isEmpty()) row.add("gone", run.gone);
      if (!early.isEmpty()) row.add("early", early);
      row.addProperty("can", level.getGameRules().get(GameRules.SPAWNER_BLOCKS_WORK) && c.scene.difficulty != 0 && level.getGameRules().get(GameRules.SPAWN_MOBS));
      int before = level.mobs.size();
      var far = new JsonArray();
      for (var m : run.living()) { var a = new JsonArray(); a.add(m.getUUID().toString()); a.add(m.getX()); a.add(m.getY()); a.add(m.getZ()); far.add(a); }
      row.add("mobs", far);
      spawner.getTrialSpawner().tickServer(level, c.at, level.block.getValue(TrialSpawnerBlock.OMINOUS));
      for (var m : level.mobs.subList(before, level.mobs.size())) run.born.put(m.getUUID(), (int) level.clock);
      if (!level.actions.isEmpty()) row.add("actions", level.actions);
      level.entities.removeIf(Entity::isRemoved);
      row.addProperty("random", Long.toString(level.state()));
      var now = spawner.saveCustomOnly(NaturalSpawnOracle.registries);
      if (!now.equals(saved)) { saved = now; row.addProperty("saved", now.toString()); }
      var tag = spawner.getUpdateTag(NaturalSpawnOracle.registries);
      if (!tag.equals(sent)) { sent = tag; row.addProperty("sent", tag.toString()); }
      ticks.add(row);
    }
    var o = c.scene.json();
    var at = new JsonArray(); at.add(c.at.getX()); at.add(c.at.getY()); at.add(c.at.getZ());
    o.add("at", at);
    o.addProperty("nbt", c.nbt); o.addProperty("state", c.state); o.addProperty("clock", c.clock);
    o.addProperty("random", Long.toString(NaturalSpawnOracle.seedOf(new LegacyRandomSource(c.seed))));
    o.add("sequences", server.starts);
    o.add("ticks", ticks);
    return o;
  }

  static String configs(String kind, int cooldown) {
    return "{normal_config:\"minecraft:trial_chamber/" + kind + "/normal\",ominous_config:\"minecraft:trial_chamber/" + kind + "/ominous\""
        + ",target_cooldown_length:" + cooldown + "}";
  }

  /** A chamber: a stone box of half-width `r` and height `h` with the spawner on a pillar at its middle. */
  static void room(Case c, int r, int h) {
    c.scene.fill(-r - 2, 60, -r - 2, r + 2, 66 + h, r + 2, Blocks.TUFF_BRICKS).fill(-r, 65, -r, r, 64 + h, r, Blocks.AIR)
        .fill(0, 65, 0, 0, 65, 0, Blocks.TRIAL_SPAWNER);
  }

  static void give(Hero h, Holder<MobEffect> e, int amplifier) { h.held.put(e, new MobEffectInstance(e, 6000, amplifier)); }

  static List<Case> all() {
    var cases = new ArrayList<Case>();

    // One player comes in, with others who do not count, wins and is paid; again after the rest.
    var one = new Case("one player", 11, 1500, configs("melee/zombie", 300)).player(40.5, 65, 0.5).player(4.5, 65, 0.5).player(-4.5, 65, 0.5).player(5.5, 65, 17.5);
    one.state = "inactive";
    one.scene.light(4, 66, 4, 14);
    room(one, 12, 6);
    one.script((t, r) -> {
      if (t == 0) { r.hero(1).creative = true; r.hero(2).spectator = true; }
      if (t == 100) r.hero(0).at(6.5, 65, -3.5);
      if (t == 700) r.hero(0).at(60.5, 65, 0.5);
      if (t == 1100) r.hero(0).at(-7.5, 65, -7.5);
    });
    cases.add(one);

    // Three players, the later ones found through the wall; one leaves the game.
    var three = new Case("three players", 23, 1500, configs("ranged/skeleton", 200)).player(5.5, 65, 5.5).player(20.5, 65, 0.5).player(20.5, 65, 5.5);
    room(three, 9, 5);
    three.scene.fill(4, 65, -9, 4, 69, -2, Blocks.GLASS).fill(-4, 65, 2, -4, 65, 9, Blocks.OAK_FENCE);
    three.killAfter = 60;
    three.script((t, r) -> {
      if (t == 130) r.hero(1).at(11.5, 65, 0.5);
      if (t == 300) r.hero(2).at(-6.5, 65, -6.5);
      if (t == 420) r.hero(0).away = true;
    });
    cases.add(three);

    // Bad Omen II at the start: ominous all through, items from above, and its rest finds nobody.
    var bad = new Case("bad omen", 37, 2600, configs("ranged/poison_skeleton", 400)).player(5.5, 65, 5.5).player(-5.5, 65, 3.5);
    room(bad, 11, 8);
    bad.killAfter = 90;
    bad.script((t, r) -> { if (t == 0) give(r.hero(0), MobEffects.BAD_OMEN, 1); });
    cases.add(bad);

    // Trial Omen walks into a running trial, beside a player with Bad Omen.
    var joins = new Case("trial omen joins", 41, 1400, configs("small_melee/baby_zombie", 250)).player(5.5, 65, 5.5).player(30.5, 65, 0.5).player(31.5, 65, 0.5);
    room(joins, 10, 4);
    joins.killAfter = 70;
    joins.script((t, r) -> {
      if (t == 0) { give(r.hero(1), MobEffects.BAD_OMEN, 0); give(r.hero(2), MobEffects.TRIAL_OMEN, 0); }
      if (t == 160) { r.hero(1).at(-3.5, 65, 5.5); r.hero(2).at(-5.5, 65, 5.5); }
    });
    cases.add(joins);

    // Bad Omen into its rest wakes it.
    var rest = new Case("omen in the rest", 53, 1900, configs("slow_ranged/stray", 700)).player(4.5, 65, 4.5);
    room(rest, 10, 5);
    rest.player(-20.5, 65, 0.5);
    rest.script((t, r) -> {
      if (t == 1350) {
        if (r.spawner.getState() != TrialSpawnerState.COOLDOWN) throw new IllegalStateException("not at rest: " + r.spawner.getState());
        give(r.hero(0), MobEffects.BAD_OMEN, 2);
      }
    });
    cases.add(rest);

    // Its rules go off and on, and the world turns peaceful.
    var rules = new Case("rules", 61, 700, configs("melee/husk", 200)).player(4.5, 65, 4.5);
    room(rules, 10, 5);
    rules.killAfter = 200;
    rules.script((t, r) -> {
      if (t == 150) r.level.getGameRules().set(GameRules.SPAWNER_BLOCKS_WORK, false, null);
      if (t == 200) r.level.getGameRules().set(GameRules.SPAWNER_BLOCKS_WORK, true, null);
      if (t == 350) r.level.getGameRules().set(GameRules.SPAWN_MOBS, false, null);
      if (t == 380) r.level.getGameRules().set(GameRules.SPAWN_MOBS, true, null);
      if (t == 500) r.level.scene.difficulty = 0;
    });
    cases.add(rules);

    // Slimes of their sizes in a low and narrow room, most spots taken or hidden.
    var slimes = new Case("slimes", 71, 900, configs("small_melee/slime", 200)).player(3.5, 65, 3.5);
    room(slimes, 4, 3);
    slimes.scene.fill(2, 65, -4, 2, 66, 0, Blocks.TUFF_BRICKS).fill(-3, 65, 2, -1, 65, 4, Blocks.WATER);
    slimes.killAfter = 120;
    cases.add(slimes);

    var breeze = new Case("breezes", 83, 900, configs("breeze", 200)).player(3.5, 65, 3.5).player(-3.5, 65, 3.5);
    room(breeze, 7, 6);
    breeze.killAfter = 110;
    cases.add(breeze);

    // Mobs that stray too far or go on their own no longer count.
    var stray = new Case("strayed", 97, 600, configs("small_melee/spider".replace("small_melee", "melee"), 200)).player(4.5, 65, 4.5);
    room(stray, 10, 5);
    stray.killAfter = -1;
    stray.script((t, r) -> {
      var all = r.living();
      if (t % 60 == 0 && !all.isEmpty()) {
        var m = all.get(0);
        NaturalSpawnOracle.field(Entity.class, "position").set(m, new Vec3(t % 120 == 0 ? 47.5 : 48.5, 65, 0.5));
        NaturalSpawnOracle.field(Entity.class, "blockPosition").set(m, new BlockPos(t % 120 == 0 ? 47 : 48, 65, 0));
        m.setBoundingBox(m.getType().getDimensions().makeBoundingBox(m.position()));
      }
      if (t == 330 && !all.isEmpty()) r.kill(all.get(all.size() - 1));
    });
    cases.add(stray);

    // A spawn egg, then one with data of its own, on a running spawner.
    var egg = new Case("spawn eggs", 101, 900, configs("melee/zombie", 200)).player(4.5, 65, 4.5);
    room(egg, 10, 5);
    egg.script((t, r) -> {
      if (t == 140) {
        r.level.note("egg", "{id:\"minecraft:creeper\"}");
        r.spawner.setEntityId(EntityTypes.CREEPER, r.level.getRandom());
      }
      if (t == 500) {
        r.level.note("egg", "{id:\"minecraft:slime\",Size:3,CustomName:\"Big\"}");
        r.spawner.setEntityData(TypedEntityData.of(EntityTypes.SLIME, parse("{Size:3,CustomName:\"Big\"}")), r.level.getRandom());
      }
    });
    cases.add(egg);

    // Written out in place: fractions, a place of its own, light limits, no tables; a cube of rock leaves few spots.
    var inline = new Case("inline", 113, 700, "{required_player_range:6,target_cooldown_length:150,normal_config:{spawn_range:2,total_mobs:2.5f,simultaneous_mobs:1.5f,"
        + "total_mobs_added_per_player:0.75f,simultaneous_mobs_added_per_player:0.5f,ticks_between_spawn:15,loot_tables_to_eject:[],spawn_potentials:["
        + "{weight:2,data:{entity:{id:\"minecraft:zombie\",Pos:[3.5d,65.0d,-2.5d]}}},"
        + "{weight:3,data:{entity:{id:\"minecraft:cow\"},custom_spawn_rules:{block_light_limit:{min_inclusive:0,max_inclusive:12},sky_light_limit:0}}},"
        + "{weight:1,data:{entity:{id:\"minecraft:drowned\"},equipment:{loot_table:\"minecraft:equipment/trial_chamber_melee\",slot_drop_chances:{mainhand:0.5f,head:2.0f}}}}]}}")
        .player(3.5, 65, 3.5).player(-3.5, 65, 3.5);
    room(inline, 5, 3);
    inline.scene.light(0, 66, 0, 14).fill(-5, 64, -5, 5, 64, 5, Blocks.GRASS_BLOCK);
    inline.killAfter = 40;
    cases.add(inline);

    // Without anything to spawn it stays as it is.
    var empty = new Case("empty", 127, 60, "{}").player(3.5, 65, 3.5);
    empty.state = "inactive";
    room(empty, 5, 3);
    cases.add(empty);

    // Saved in the middle of a trial: its mobs are gone, a next spawn waits, three are left to pay.
    var saved = new Case("saved", 131, 500, "{normal_config:\"minecraft:trial_chamber/melee/husk/normal\",target_cooldown_length:500,cooldown_ends_at:5490L,"
        + "registered_players:[[I;1,2,3,4],[I;5,6,7,8],[I;9,10,11,12]],current_mobs:[],spawn_data:{entity:{id:\"minecraft:husk\"}}}").player(50.5, 65, 3.5);
    saved.state = "waiting_for_reward_ejection";
    room(saved, 8, 5);
    cases.add(saved);
    return cases;
  }

  /** Where nothing is loaded: an entity there meets no fluid. */
  static class Void extends TrialProbe {
    public net.minecraft.world.level.chunk.ChunkAccess getChunk(int x, int z, net.minecraft.world.level.chunk.status.ChunkStatus s, boolean load) { return null; }
  }

  /** Item spawners of each item, ticked until they are gone. */
  static JsonArray hanging() throws Exception {
    var out = new JsonArray();
    var scene = new NaturalSpawnOracle.Scene("hanging", "minecraft:overworld", "minecraft:plains");
    int delay = 30;
    for (var item : BuiltInRegistries.ITEM) {
      if (!(item instanceof net.minecraft.world.item.ProjectileItem) && item != net.minecraft.world.item.Items.TRIAL_KEY
          && item != net.minecraft.world.item.Items.TNT && item != net.minecraft.world.item.Items.ENDER_PEARL) continue;
      var level = NaturalSpawnOracle.probe(scene, Void.class);
      level.heroes = new ArrayList<>(); level.mobs = new ArrayList<>(); level.actions = new JsonArray(); level.at = BlockPos.ZERO; level.clock = 100;
      level.finalizeRandom = new LegacyRandomSource(delay);
      NaturalSpawnOracle.setFinal(net.minecraft.world.level.Level.class, "soundSeedGenerator", level, new LegacyRandomSource(delay));
      var s = OminousItemSpawner.create(level, new ItemStack(item));
      s.setPos(3.5, 71.25, -2.5);
      NaturalSpawnOracle.field(OminousItemSpawner.class, "spawnItemAfterTicks").setLong(s, delay);
      var row = new JsonObject();
      row.add("item", item(s.getItem())); row.addProperty("delay", delay);
      var ticks = new JsonArray();
      while (!s.isRemoved()) {
        level.actions = new JsonArray();
        s.tickCount++;
        s.tick();
        ticks.add(level.actions);
      }
      row.add("ticks", ticks);
      out.add(row);
      delay = delay == 30 ? 60 : delay + 1;
    }
    return out;
  }

  static void cases(Path out) throws Exception {
    var rows = new JsonArray();
    int actions = 0;
    for (var c : all()) {
      var row = run(c);
      var kinds = new TreeMap<String, Integer>();
      for (var t : row.getAsJsonArray("ticks")) {
        var list = t.getAsJsonObject().getAsJsonArray("actions");
        if (list != null) for (var a : list) { kinds.merge(a.getAsJsonArray().get(0).getAsString(), 1, Integer::sum); actions++; }
      }
      System.out.println(c.scene.name + ": " + kinds);
      rows.add(row);
    }
    var root = new JsonObject();
    root.addProperty("version", Pin.VERSION);
    root.add("cases", rows);
    root.add("hanging", hanging());
    Files.writeString(out, new Gson().toJson(root));
    System.out.println("PASS: " + rows.size() + " trials, " + actions + " actions");
  }

  /** The world registries and the reloadable ones (loot tables), as a server loads them. */
  static void load() throws Exception {
    MiningToolOracle.initialize();
    NaturalSpawnOracle.unsafe = (sun.misc.Unsafe) NaturalSpawnOracle.field(sun.misc.Unsafe.class, "theUnsafe").get(null);
    try (var resources = new net.minecraft.server.packs.resources.MultiPackResourceManager(net.minecraft.server.packs.PackType.SERVER_DATA,
        List.of(net.minecraft.server.packs.repository.ServerPacksSource.createVanillaPackSource().fullResources()))) {
      var layered = RegistryLayer.createRegistryAccess();
      var pending = net.minecraft.tags.TagLoader.loadTagsForExistingRegistries(resources, layered.getLayer(RegistryLayer.STATIC));
      var context = net.minecraft.tags.TagLoader.buildUpdatedLookups(layered.getAccessForLoading(RegistryLayer.WORLD), pending);
      var world = RegistryDataLoader.load(resources, context, RegistryDataLoader.WORLD_REGISTRIES, Runnable::run).join();
      pending.forEach(Registry.PendingTags::apply);
      var all = Stream.concat(context.stream(), world.listRegistries()).toList();
      var later = RegistryDataLoader.load(resources, all, RegistryDataLoader.RELOADABLE_REGISTRIES, Runnable::run).join();
      var lookup = HolderLookup.Provider.create(Stream.concat(all.stream(), later.listRegistries()));
      BuiltInRegistries.DATA_COMPONENT_INITIALIZERS.build(lookup).forEach(p -> p.apply());
      NaturalSpawnOracle.registries = layered.replaceFrom(RegistryLayer.WORLD, world).compositeAccess();
      reloadable = new ReloadableServerRegistries.Holder(lookup);
    }
  }

  public static void main(String[] args) throws Exception {
    load();
    switch (args[0]) {
      case "facts" -> facts(Path.of(args[1]));
      case "cases" -> cases(Path.of(args[1]));
      default -> throw new IllegalArgumentException(args[0]);
    }
  }
}
