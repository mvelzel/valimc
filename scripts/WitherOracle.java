import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import java.util.function.Consumer;
import net.minecraft.core.BlockPos;
import net.minecraft.world.Difficulty;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.boss.wither.WitherBoss;
import net.minecraft.world.entity.player.Player;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.block.state.properties.BlockStateProperties;
import net.minecraft.world.phys.Vec3;

/**
 * Withers (VMC-045b2a) ticking whole, in MobAiOracle's probe level and trace
 * format (`MobAiOracle.run`): charging to their blast, wandering, fighting
 * with every head, breaking blocks after a hurt, powered and dying. `cases
 * OUT` writes the traces `check_mob_ai.exs` replays.
 */
public class WitherOracle {
  static class Arena extends MobAiOracle.Probe {
    Consumer<WitherBoss> prep; Difficulty difficulty; boolean griefing;

    void prepare(Mob m, int index) {
      try { if (index == 0) AllayOracle.connect(this); } catch (Exception e) { throw new RuntimeException(e); }
      if (m instanceof WitherBoss w) prep.accept(w);
    }

    Player hitter(Player found, Player listed) { return listed; }
    public Difficulty getDifficulty() { return difficulty; }
    // A head's target by its id (`Level.getEntity`).
    public Entity getEntity(int id) {
      for (var e : entities) if (e.getId() == id && !e.isRemoved()) return e;
      return null;
    }

    // Its blast is recorded, not run.
    public void explode(Entity source, net.minecraft.world.damagesource.DamageSource damage, net.minecraft.world.level.ExplosionDamageCalculator calc,
        double x, double y, double z, float radius, boolean fire, net.minecraft.world.level.Level.ExplosionInteraction interaction,
        net.minecraft.core.particles.ParticleOptions small, net.minecraft.core.particles.ParticleOptions large,
        net.minecraft.util.random.WeightedList<net.minecraft.core.particles.ExplosionParticleInfo> particles,
        net.minecraft.core.Holder<net.minecraft.sounds.SoundEvent> sound) {
      if (fire || interaction != net.minecraft.world.level.Level.ExplosionInteraction.MOB) throw new AssertionError("an unexpected blast");
      var o = new JsonObject(); o.addProperty("explode", Float.floatToRawIntBits(radius));
      o.add("at", MobAiOracle.bits(new Vec3(x, y, z)));
      sounds.computeIfAbsent(current, k -> new ArrayList<>()).add(o);
    }
    public void globalLevelEvent(int type, BlockPos pos, int data) { levelEvent(null, type, pos, data); }

    // A block set to what it is changes nothing (plain water).
    public boolean setBlock(BlockPos p, BlockState s, int flags, int recursion) {
      return getBlockState(p) != s && super.setBlock(p, s, flags, recursion);
    }
    // `destroyBlock` without the drops, which are the loot tables'.
    public boolean destroyBlock(BlockPos p, boolean drop, Entity breaker, int recursion) {
      if (!drop || breaker != current) throw new AssertionError("broken without drops or by another");
      var state = getBlockState(p);
      if (state.isAir()) return false;
      levelEvent(null, 2001, p, Block.getId(state));
      return setBlock(p, state.getFluidState().createLegacyBlock(), 3, recursion);
    }
    // Its star and orbs are its death's; the four numbers the star's motion
    // took are given back.
    public boolean addFreshEntity(Entity e) {
      if (e instanceof net.minecraft.world.entity.item.ItemEntity) try {
        var field = net.minecraft.world.level.levelgen.LegacyRandomSource.class.getDeclaredField("seed"); field.setAccessible(true);
        var seed = (java.util.concurrent.atomic.AtomicLong)field.get(getRandom());
        for (int i = 0; i < 4; i++) seed.set((seed.get() - 0xBL) * 0xDFE05BCB1365L & (1L << 48) - 1);
      } catch (ReflectiveOperationException x) { throw new AssertionError(x); }
      return e instanceof net.minecraft.world.entity.item.ItemEntity || e instanceof ExperienceOrb || super.addFreshEntity(e);
    }

    void scene(JsonObject out) {
      if (!griefing) out.addProperty("mob_griefing", false);
      out.addProperty("difficulty", difficulty.getSerializedName());
    }
  }

  static final List<MobAiOracle.Hit> UNHIT = List.of();
  static final Consumer<WitherBoss> PLAIN = w -> {};

  static JsonObject run(Arena level, String name, Consumer<WitherBoss> prep, List<MobAiOracle.Block> blocks, List<MobAiOracle.Spawn> spawns,
      List<MobAiOracle.Stand> stands, List<MobAiOracle.Hit> hits, int ticks) throws Exception {
    return run(level, name, prep, Difficulty.NORMAL, true, blocks, spawns, stands, hits, ticks);
  }
  static JsonObject run(Arena level, String name, Consumer<WitherBoss> prep, Difficulty difficulty, boolean griefing, List<MobAiOracle.Block> blocks,
      List<MobAiOracle.Spawn> spawns, List<MobAiOracle.Stand> stands, List<MobAiOracle.Hit> hits, int ticks) throws Exception {
    level.prep = prep; level.difficulty = difficulty; level.griefing = griefing;
    level.rules.set(net.minecraft.world.level.gamerules.GameRules.MOB_GRIEFING, griefing, null);
    return MobAiOracle.run(level, name, blocks, spawns, stands, hits, ticks);
  }

  static MobAiOracle.Spawn wither(double x, double y, double z, long seed) { return spawn("minecraft:wither", x, y, z, seed, Map.of()); }
  static MobAiOracle.Spawn spawn(String type, double x, double y, double z, long seed, Map<String, Object> data) {
    return new MobAiOracle.Spawn(type, new Vec3(x, y, z), 0, seed, data);
  }
  /** A mob that stands there. */
  static MobAiOracle.Spawn still(String type, double x, double y, double z, long seed) { return spawn(type, x, y, z, seed, Map.of("no_ai", true)); }
  static MobAiOracle.Stand stand(double x, double y, double z, String mode) { return new MobAiOracle.Stand(new Vec3(x, y, z), mode, null); }
  static List<MobAiOracle.Block> one(int x, int y, int z, BlockState state) { return MobAiOracle.box(x, y, z, x, y, z, state); }

  static JsonObject cases(Arena level) throws Exception {
    var stone = Blocks.STONE.defaultBlockState(); var air = Blocks.AIR.defaultBlockState();
    var floor = MobAiOracle.floor(63, 30, stone);
    var cases = new JsonArray(); var alone = List.<MobAiOracle.Stand>of();
    // Built, it charges to its blast, then turns on the player by it.
    cases.add(run(level, "wither_charge", WitherBoss::makeInvulnerable, floor, List.of(wither(.5, 64, .5, 1201L)), List.of(stand(8.5, 64, 6.5, "survival")),
      List.of(new MobAiOracle.Hit(30, 0, 0, 5.0F)), 300));
    // Nothing to fight: it wanders, looks at a player it may not hit, and its
    // side heads shoot blue skulls about; on easy they do not.
    cases.add(run(level, "wither_wander", PLAIN, floor, List.of(wither(.5, 66, .5, 1213L)), List.of(stand(5.5, 64, 4.5, "creative")), UNHIT, 900));
    cases.add(run(level, "wither_easy", PLAIN, Difficulty.EASY, true, floor, List.of(wither(.5, 66, .5, 1217L)), alone, UNHIT, 500));
    // The undead are left alone.
    cases.add(run(level, "wither_friends", PLAIN, floor, List.of(wither(.5, 66, .5, 1223L), still("minecraft:zombie", 6.5, 64, 2.5, 1229L),
      still("minecraft:phantom", -5.5, 66, 2.5, 1231L)), alone, UNHIT, 300));
    // A player: near and seen, far off, and behind a wall it cannot see through.
    cases.add(run(level, "wither_player", PLAIN, floor, List.of(wither(.5, 66, .5, 1237L)), List.of(stand(10.5, 64, 7.5, "survival")), UNHIT, 500));
    cases.add(run(level, "wither_far", PLAIN, floor, List.of(wither(-20.5, 70, -12.5, 1249L)), List.of(stand(14.5, 64, 9.5, "survival")), UNHIT, 400));
    var bedrock = Blocks.BEDROCK.defaultBlockState();
    var vault = MobAiOracle.scene(floor, MobAiOracle.box(6, 64, 6, 12, 69, 12, bedrock), MobAiOracle.box(7, 64, 7, 11, 68, 11, air));
    cases.add(run(level, "wither_unseen", PLAIN, vault, List.of(wither(.5, 66, .5, 1259L)), List.of(stand(9.5, 64, 9.5, "survival")), UNHIT, 300));
    // Each head its own of several.
    var herd = List.of(wither(.5, 67, .5, 1277L), still("minecraft:cow", 7.5, 64, 3.5, 1279L), still("minecraft:pig", -8.5, 64, 5.5, 1283L),
      still("minecraft:cow", 2.5, 64, -11.5, 1289L), still("minecraft:zombie", -4.5, 64, -5.5, 1291L));
    cases.add(run(level, "wither_herd", PLAIN, floor, herd, alone, UNHIT, 600));
    cases.add(run(level, "wither_herd_player", PLAIN, Difficulty.HARD, true, floor, herd, List.of(stand(12.5, 64, -4.5, "survival")), UNHIT, 400));
    // Struck in a room of all sorts, it breaks what it may, again and again.
    var room = new ArrayList<>(MobAiOracle.scene(floor, MobAiOracle.box(-6, 64, -6, 6, 74, 6, stone), MobAiOracle.box(-1, 64, -1, 1, 67, 1, air)));
    room.addAll(MobAiOracle.box(-2, 65, -2, -2, 66, 2, bedrock)); room.addAll(one(2, 64, 0, Blocks.WATER.defaultBlockState()));
    room.addAll(one(2, 65, 0, Blocks.OAK_SLAB.defaultBlockState().setValue(BlockStateProperties.WATERLOGGED, true)));
    room.addAll(one(2, 66, 1, Blocks.OAK_LEAVES.defaultBlockState())); room.addAll(one(0, 67, 2, Blocks.OBSIDIAN.defaultBlockState()));
    room.addAll(one(1, 65, 2, Blocks.LAVA.defaultBlockState())); room.addAll(one(0, 65, -2, Blocks.BARRIER.defaultBlockState()));
    var blows = List.of(new MobAiOracle.Hit(10, 0, 0, 4.0F), new MobAiOracle.Hit(15, 0, 0, 4.0F), new MobAiOracle.Hit(60, 0, 0, 9.0F), new MobAiOracle.Hit(62, 0, 0, 3.0F),
      new MobAiOracle.Hit(140, 0, 0, 7.0F));
    cases.add(run(level, "wither_breaks", PLAIN, room, List.of(wither(.5, 64, .5, 1297L)), List.of(stand(9.5, 64, 9.5, "survival")), blows, 260));
    cases.add(run(level, "wither_no_griefing", PLAIN, Difficulty.NORMAL, false, room, List.of(wither(.5, 64, .5, 1301L)), List.of(stand(9.5, 64, 9.5, "survival")), blows, 120));
    // Below half health it no longer keeps above what it fights.
    cases.add(run(level, "wither_powered", w -> w.setHealth(149.0F), floor, List.of(wither(.5, 68, .5, 1303L)), List.of(stand(9.5, 64, 5.5, "survival")),
      List.of(new MobAiOracle.Hit(40, 0, 0, 20.0F)), 400));
    cases.add(run(level, "wither_heals_over", w -> w.setHealth(148.0F), floor, List.of(wither(.5, 68, .5, 1307L)), List.of(stand(9.5, 64, 5.5, "survival")), UNHIT, 200));
    // Dying, it goes on at what it fought.
    cases.add(run(level, "wither_dies", w -> w.setHealth(5.0F), floor, List.of(wither(.5, 68, .5, 1319L)), List.of(stand(12.5, 64, 9.5, "survival")),
      List.of(new MobAiOracle.Hit(50, 0, 0, 40.0F)), 68));
    // Cobwebs do not hold it; water does.
    var thicket = MobAiOracle.scene(floor, MobAiOracle.box(3, 64, -3, 6, 72, 9, Blocks.COBWEB.defaultBlockState()));
    cases.add(run(level, "wither_webs", PLAIN, thicket, List.of(wither(.5, 64, .5, 1321L)), List.of(stand(16.5, 64, 6.5, "survival")), UNHIT, 200));
    var lake = MobAiOracle.scene(MobAiOracle.floor(54, 16, stone), MobAiOracle.box(-16, 55, -16, 16, 62, 16, Blocks.WATER.defaultBlockState()));
    cases.add(run(level, "wither_water", PLAIN, lake, List.of(wither(.5, 56, .5, 1327L)), alone, UNHIT, 400));
    cases.add(run(level, "wither_water_player", PLAIN, lake, List.of(wither(.5, 56, .5, 1361L)), List.of(stand(8.5, 55, 5.5, "survival")),
      List.of(new MobAiOracle.Hit(20, 0, 0, 4.0F)), 200));
    var out = new JsonObject(); out.addProperty("version", "26.3");
    out.addProperty("server_sha1", "33680f5f2ac32864d6d7cf5e56a705fdb3e05f4c"); out.add("cases", cases);
    return out;
  }

  public static void main(String[] args) throws Exception {
    if (!args[0].equals("cases")) throw new IllegalArgumentException("usage: WitherOracle cases OUT.json");
    var level = MobAiOracle.setup(Arena.class);
    // Each place's fluid keeps its own shape (as BeeOracle has it).
    for (var fluid : List.of(net.minecraft.world.level.material.Fluids.WATER, net.minecraft.world.level.material.Fluids.FLOWING_WATER))
      MobAiOracle.setFinal(net.minecraft.world.level.material.FlowingFluid.class, "shapes", fluid, new IdentityHashMap<Object, Object>() {
        public Object computeIfAbsent(Object k, java.util.function.Function<? super Object, ?> f) { return f.apply(k); }
      });
    var out = cases(level);
    Files.writeString(java.nio.file.Path.of(args[1]), new GsonBuilder().disableHtmlEscaping().serializeNulls().create().toJson(out));
    var seen = new TreeSet<String>();
    for (var c : out.getAsJsonArray("cases")) {
      var o = c.getAsJsonObject(); var here = new TreeMap<String, Integer>();
      for (var t : o.getAsJsonArray("ticks")) {
        var row = t.getAsJsonArray().get(0).getAsJsonObject();
        for (var g : row.get("goals").getAsString().split(",")) if (!g.isEmpty()) here.merge(g.replaceAll("^\\d+:", ""), 1, Integer::sum);
        for (var s : row.getAsJsonArray("sounds")) {
          var e = s.getAsJsonObject();
          if (e.has("event")) here.merge("event " + e.get("event").getAsInt(), 1, Integer::sum);
          if (e.has("explode")) here.merge("explode", 1, Integer::sum);
          if (e.has("dangerous")) here.merge(e.get("dangerous").getAsBoolean() ? "blue skull" : "skull", 1, Integer::sum);
        }
      }
      seen.addAll(here.keySet());
      System.out.println(o.get("name").getAsString() + ": " + here);
    }
    for (var needed : List.of("explode", "event 1022", "event 1023", "event 1024", "event 2001", "skull", "blue skull"))
      if (!seen.contains(needed)) throw new AssertionError("no scene shows " + needed);
    System.out.println("PASS: " + out.getAsJsonArray("cases").size() + " vanilla traces of withers");
  }
}
