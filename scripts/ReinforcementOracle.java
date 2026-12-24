import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.BlockPos;
import net.minecraft.util.RandomSource;
import net.minecraft.world.DifficultyInstance;
import net.minecraft.world.damagesource.DamageSource;
import net.minecraft.world.damagesource.DamageSources;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.ai.attributes.Attributes;
import net.minecraft.world.entity.monster.zombie.*;
import net.minecraft.world.level.Level;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.levelgen.LegacyRandomSource;

/**
 * Vanilla's `Zombie.hurtServer` (VMC-097j) over NaturalSpawnOracle's scenes:
 * a zombie, husk, zombie villager or drowned hurt by another mob, its random
 * and the level's seeded. `fixtures OUT` writes per run the caller's chance,
 * its random where the hurt itself is over (`getTarget` is the first thing the
 * call reads) and after the call, the level random before and where the one
 * that came starts its `finalizeSpawn`, the block that one stands on, and
 * the charge either is left with.
 */
public class ReinforcementOracle {
  static final int SEEDS = 60;

  static class Probe extends NaturalSpawnOracle.Probe {
    /** The level random as the one that came starts its spawn. */
    Long placed;
    public DifficultyInstance getCurrentDifficultyAt(BlockPos p) {
      if (placed == null) placed = seed(finalizeRandom);
      return super.getCurrentDifficultyAt(p);
    }
    public void broadcastDamageEvent(Entity e, DamageSource s) {}
    public void playSound(Entity except, double x, double y, double z, net.minecraft.sounds.SoundEvent s, net.minecraft.sounds.SoundSource c, float v, float p) {}
    public void addFreshEntityWithPassengers(Entity e) { spawned.add(e); }
    public net.minecraft.server.level.ServerLevel getLevel() { return this; }
  }

  /** The hurt mob's random as the call begins, and what it is after. */
  static class Call { Long random; LivingEntity target; LivingEntity read(Mob m) { random = seed(m.getRandom()); return target; } }

  static class Caller extends Zombie {
    Call call; Caller(EntityType<? extends Zombie> t, Level l) { super(t, l); }
    public LivingEntity getTarget() { return call == null ? null : call.read(this); }
  }
  static class CallingHusk extends Husk {
    Call call; CallingHusk(EntityType<? extends Husk> t, Level l) { super(t, l); }
    public LivingEntity getTarget() { return call == null ? null : call.read(this); }
  }
  static class CallingDrowned extends Drowned {
    Call call; CallingDrowned(EntityType<? extends Drowned> t, Level l) { super(t, l); }
    public LivingEntity getTarget() { return call == null ? null : call.read(this); }
  }

  static long seed(RandomSource r) {
    try { return NaturalSpawnOracle.seedOf(r); } catch (Exception e) { throw new RuntimeException(e); }
  }

  record Case(NaturalSpawnOracle.Scene scene, EntityType<?> type, double[] at, double chance) {}

  static Double charge(Zombie z, String id) {
    var modifier = z.getAttribute(Attributes.SPAWN_REINFORCEMENTS_CHANCE).getModifier(net.minecraft.resources.Identifier.withDefaultNamespace(id));
    return modifier == null ? null : modifier.amount();
  }

  @SuppressWarnings("unchecked")
  static JsonObject run(Case c) throws Exception {
    var runs = new JsonArray();
    int came = 0;
    for (int n = 1; n <= SEEDS; n++) {
      var level = NaturalSpawnOracle.probe(c.scene, Probe.class);
      level.sources = new DamageSources(NaturalSpawnOracle.registries);
      var call = new Call();
      Zombie zombie;
      if (c.type == EntityTypes.HUSK) { var z = new CallingHusk(EntityTypes.HUSK, level); z.call = call; zombie = z; }
      else if (c.type == EntityTypes.DROWNED) { var z = new CallingDrowned(EntityTypes.DROWNED, level); z.call = call; zombie = z; }
      else { var z = new Caller((EntityType<? extends Zombie>) c.type, level); z.call = call; zombie = z; }
      zombie.snapTo(c.at[0], c.at[1], c.at[2], 0, 0);
      zombie.getAttribute(Attributes.SPAWN_REINFORCEMENTS_CHANCE).setBaseValue(c.chance);
      zombie.getRandom().setSeed(n * 7919L);
      var attacker = EntityTypes.SPIDER.create(level, EntitySpawnReason.NATURAL);
      // Half after one already, half for who hurt it; one in five called before.
      if (n % 2 == 0) call.target = EntityTypes.IRON_GOLEM.create(level, EntitySpawnReason.NATURAL);
      var random = new LegacyRandomSource(n * 104729L + c.scene.name.hashCode());
      level.finalizeRandom = random;
      long start = seed(random);
      int calls = n % 5 == 0 ? 2 : 1;
      for (int i = 0; i < calls; i++) {
        zombie.setHealth(20); NaturalSpawnOracle.field(LivingEntity.class, "damageCooldownTime").setInt(zombie, 0);
        level.placed = null;
        call.random = null;
        long before = seed(random);
        int had = level.spawned.size();
        if (!zombie.hurtServer(level, level.sources.mobAttack(attacker), 1)) throw new IllegalStateException("not hurt");
        var run = new JsonArray();
        double held = i == 0 ? c.chance : c.chance - (had > 0 ? 0.05 : 0);
        run.add(held); run.add(call.random); run.add(seed(zombie.getRandom()));
        run.add(before); run.add(level.placed == null ? seed(random) : level.placed);
        if (level.spawned.size() > had) {
          var z = (Zombie) level.spawned.getLast(); // after its chicken
          var expected = call.target == null ? attacker : call.target;
          if (z.getTarget() != expected) throw new IllegalStateException("after another");
          var at = new JsonArray();
          for (double v : new double[]{z.getX(), z.getY(), z.getZ()}) { if (v != Math.floor(v)) throw new IllegalStateException("off its corner"); at.add((int) v); }
          run.add(at); came++;
          run.add(charge(z, "reinforcement_callee_charge"));
        } else { run.add(JsonNull.INSTANCE); run.add(JsonNull.INSTANCE); }
        var charge = charge(zombie, "reinforcement_caller_charge");
        run.add(charge);
        runs.add(run);
      }
    }
    var o = c.scene.json();
    o.addProperty("type", NaturalSpawnOracle.id(c.type));
    var at = new JsonArray(); for (double v : c.at) at.add(v);
    o.add("at", at);
    o.add("runs", runs);
    System.err.println(c.scene.name + ": " + came + " came in " + runs.size() + " hurts");
    return o;
  }

  /** Floors 10 blocks apart, so spots above and below the caller hold one too. */
  static NaturalSpawnOracle.Scene floors(String name, String biome, int darken) {
    var s = new NaturalSpawnOracle.Scene(name, "minecraft:overworld", biome);
    s.difficulty = 3; s.darken = darken;
    s.ground(64, Blocks.GRASS_BLOCK, Blocks.STONE);
    for (int y = 34; y < 110; y += 10) s.fill(-64, y + 1, -64, 79, y + 7, 79, Blocks.AIR).fill(-64, y, -64, 79, y, 79, Blocks.STONE);
    return s;
  }

  static void fixtures(Path out) throws Exception {
    double[] at = {8.3, 65, 8.7};
    var cases = new ArrayList<Case>();
    for (var type : List.of(EntityTypes.ZOMBIE, EntityTypes.HUSK, EntityTypes.ZOMBIE_VILLAGER))
      cases.add(new Case(floors("dark_" + type.toShortString(), "minecraft:plains", 11), type, at, 1.0));
    cases.add(new Case(floors("chance", "minecraft:plains", 11), EntityTypes.ZOMBIE, new double[]{-8.3, 65, -0.2}, 0.3));
    var normal = floors("normal", "minecraft:plains", 11); normal.difficulty = 2;
    cases.add(new Case(normal, EntityTypes.ZOMBIE, at, 1.0));
    // A lit floor, players near many spots, a spectator, slabs that take none.
    var mixed = floors("mixed", "minecraft:plains", 11);
    for (int x = -40; x < 40; x += 12) mixed.light(x, 65, 20, 14);
    mixed.fill(9, 65, -30, 40, 65, 40, Blocks.STONE_SLAB);
    mixed.player(-15.5, 65, -10.5).player(30.5, 75, 12.5).spectator(-20.5, 65, 20.5);
    cases.add(new Case(mixed, EntityTypes.ZOMBIE, at, 1.0));
    // Water: zombies do not come to it, drowned only there.
    for (var type : List.of(EntityTypes.ZOMBIE, EntityTypes.DROWNED)) for (var biome : List.of("minecraft:ocean", "minecraft:river")) {
      var s = new NaturalSpawnOracle.Scene("water_" + type.toShortString() + "_" + biome.substring(10), "minecraft:overworld", biome);
      s.difficulty = 3; s.darken = 11;
      s.ground(20, Blocks.SAND, Blocks.STONE).fill(-64, 21, -64, 79, 62, 0, Blocks.WATER).fill(-64, 40, 1, 79, 40, 79, Blocks.STONE);
      cases.add(new Case(s, type, new double[]{8.5, 41, 8.5}, 1.0));
    }
    var all = new JsonArray();
    for (var c : cases) all.add(run(c));
    var o = new JsonObject(); o.add("cases", all);
    Files.writeString(out, new GsonBuilder().serializeNulls().create().toJson(o));
    System.out.println("PASS: vanilla reinforcement calls in " + all.size() + " scenes.");
  }

  public static void main(String[] args) throws Exception {
    net.minecraft.SharedConstants.tryDetectVersion();
    net.minecraft.server.Bootstrap.bootStrap();
    NaturalSpawnOracle.unsafe = (sun.misc.Unsafe) NaturalSpawnOracle.field(sun.misc.Unsafe.class, "theUnsafe").get(null);
    NaturalSpawnOracle.registries = WorldgenFactsOracle.loadRegistries(List.of());
    fixtures(Path.of(args[1]));
  }
}
