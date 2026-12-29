import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import java.util.stream.Stream;
import net.minecraft.SharedConstants;
import net.minecraft.core.*;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.core.registries.Registries;
import net.minecraft.resources.Identifier;
import net.minecraft.resources.ResourceKey;
import net.minecraft.server.Bootstrap;
import net.minecraft.server.RegistryLayer;
import net.minecraft.server.packs.PackType;
import net.minecraft.server.packs.repository.ServerPacksSource;
import net.minecraft.server.packs.resources.MultiPackResourceManager;
import net.minecraft.world.Difficulty;
import net.minecraft.world.DifficultyInstance;
import net.minecraft.world.damagesource.DamageSources;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.ai.attributes.Attribute;
import net.minecraft.world.entity.ai.attributes.Attributes;
import net.minecraft.world.item.ItemStack;
import net.minecraft.world.level.biome.Biome;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.phys.Vec3;

/**
 * The overworld hostiles (VMC-043b). `facts OUT` writes what their families
 * read of vanilla beyond the AI facts: the armour `populateDefaultEquipmentSlots`
 * hands out by slot and material, the default drop chance, each family type's
 * baby dimensions, the villager type of each biome and the professions a
 * zombie villager draws from. `spawns OUT` runs `finalizeSpawn` on fresh mobs
 * over seeded level and mob randoms, at each difficulty and local difficulty,
 * spawn reason and with or without a chicken nearby: their equipment with its
 * enchantments, drop chances, flags, attribute modifiers, health, villager
 * data, the jockey they made and both randoms after. `cases OUT` ticks whole
 * vanilla mobs of the families in scenes (`MobAiOracle.run`) by night or by
 * day, with a scene light (full sky light above each column's top block),
 * the mobs prepared (equipment, babies, loot pickup, fire): each tick also
 * their fire, health, worn and held items and what their hits add.
 */
public class HostileOracle {
  static final List<String> FAMILY = List.of("minecraft:zombie", "minecraft:husk", "minecraft:zombie_villager",
      // VMC-043d.
      "minecraft:zombified_piglin",
      // VMC-110e.
      "minecraft:frostbite");
  // VMC-043d: the Nether's mobs that spawn with gear or as babies (VMC-043n1: brutes and zoglins).
  static final List<String> NETHER = List.of("minecraft:piglin", "minecraft:piglin_brute", "minecraft:zoglin");
  // Cubes' sizes (VMC-043d: `setSpawnSize`).
  static final List<String> CUBES = List.of("minecraft:magma_cube", "minecraft:slime", "minecraft:hoglin", "minecraft:wither_skeleton");
  // VMC-043b3: the skeletons.
  static final List<String> SKELETONS = List.of("minecraft:skeleton", "minecraft:stray", "minecraft:bogged", "minecraft:parched");
  // VMC-043b4: creepers and spiders.
  static final List<String> CREEPERS_SPIDERS = List.of("minecraft:creeper", "minecraft:spider", "minecraft:cave_spider");
  static final List<String> OTHERS = List.of("minecraft:enderman", "minecraft:silverfish", "minecraft:witch", "minecraft:phantom",
      "minecraft:drowned");
  // VMC-044d: illagers (a patrol's members, a structure's, a captain by chance).
  static final List<String> ILLAGERS = List.of("minecraft:vindicator", "minecraft:pillager", "minecraft:ravager", "minecraft:evoker",
      "minecraft:vex", "minecraft:illusioner");
  static final List<String> ATTRIBUTES = List.of("minecraft:follow_range", "minecraft:knockback_resistance",
      "minecraft:spawn_reinforcements", "minecraft:max_health", "minecraft:movement_speed");

  /** The probe level with a chosen difficulty and biome; spawned entities are kept, not added. */
  static class Level extends MobAiOracle.Probe {
    Difficulty difficulty = Difficulty.NORMAL;
    DifficultyInstance local;
    Holder<Biome> biome;
    List<Entity> spawned;
    Level() { }
    public Difficulty getDifficulty() { return difficulty; }
    public DifficultyInstance getCurrentDifficultyAt(BlockPos pos) { return local; }
    public Holder<Biome> getBiome(BlockPos pos) { return biome; }
    public boolean addFreshEntity(Entity e) { spawned.add(e); return true; }
    public void addFreshEntityWithPassengers(Entity e) { e.getSelfAndPassengers().forEach(spawned::add); }
    public boolean tryAddFreshEntityWithPassengers(Entity e) { addFreshEntityWithPassengers(e); return true; }
  }

  /** How a scene's mob starts: its equipment by slot, a baby, loot pickup, fire ticks. */
  record Prep(int index, Map<String, String> equipment, boolean baby, boolean loot, int fire, Set<String> flags) {
    Prep(int index, Map<String, String> equipment, boolean baby, boolean loot, int fire) { this(index, equipment, baby, loot, fire, Set.of()); }
  }

  /** The probe by night or day, lit from the sky above each column's top block. */
  static class Day extends MobAiOracle.Probe {
    boolean day;
    /** Where snow golems melt, as in the Nether. */
    boolean melts;
    List<Prep> preps = List.of();
    Day() { }
    int sky(BlockPos p) {
      for (var b : blocks.keySet()) if (b.getX() == p.getX() && b.getZ() == p.getZ() && b.getY() >= p.getY()) return 0;
      return 15;
    }
    public boolean hasChunk(int x, int z) { return true; }
    public int getBrightness(net.minecraft.world.level.LightLayer layer, BlockPos p) { return layer == net.minecraft.world.level.LightLayer.SKY ? sky(p) : 0; }
    public int getRawBrightness(BlockPos p, int darken) { return Math.max(sky(p) - darken, 0); }
    public float getLightLevelDependentMagicValue(BlockPos p) { float v = getRawBrightness(p, 0) / 15.0F; return v / (4.0F - 3.0F * v); }
    public boolean canSeeSky(BlockPos p) { return sky(p) >= 15; }
    public boolean isBrightOutside() { return day; }
    // An explosion (a creeper's) is recorded, not run.
    public void explode(Entity source, net.minecraft.world.damagesource.DamageSource damage, net.minecraft.world.level.ExplosionDamageCalculator calc,
        double x, double y, double z, float radius, boolean fire, net.minecraft.world.level.Level.ExplosionInteraction interaction,
        net.minecraft.core.particles.ParticleOptions small, net.minecraft.core.particles.ParticleOptions large,
        net.minecraft.util.random.WeightedList<net.minecraft.core.particles.ExplosionParticleInfo> particles, Holder<net.minecraft.sounds.SoundEvent> sound) {
      if (current == null) return;
      var o = new JsonObject(); o.addProperty("explode", Float.floatToRawIntBits(radius));
      var at = new JsonArray(); at.add(bits(x)); at.add(bits(y)); at.add(bits(z)); o.add("at", at);
      o.addProperty("fire", fire); o.addProperty("interaction", interaction.name().toLowerCase());
      sounds.computeIfAbsent(current, k -> new ArrayList<>()).add(o);
    }
    // A block a mob takes or puts down (an enderman's, VMC-043b5) changes the
    // scene and is recorded as the mob's.
    public boolean setBlock(BlockPos pos, net.minecraft.world.level.block.state.BlockState state, int flags, int recursion) {
      if (state.isAir()) blocks.remove(pos.immutable()); else blocks.put(pos.immutable(), state);
      if (current != null) {
        var o = new JsonObject(); var at = new JsonArray(); at.add(pos.getX()); at.add(pos.getY()); at.add(pos.getZ());
        o.add("block", at); o.addProperty("state", net.minecraft.world.level.block.Block.getId(state));
        sounds.computeIfAbsent(current, k -> new ArrayList<>()).add(o);
      }
      return true;
    }
    // A destroyed block (a silverfish waking its friends): its break event,
    // what it lets out (`spawnAfterBreak`, no loot run), then its fluid.
    public boolean destroyBlock(BlockPos pos, boolean drop, net.minecraft.world.entity.Entity breaker, int limit) {
      var state = getBlockState(pos);
      if (state.isAir()) return false;
      var fluid = getFluidState(pos);
      levelEvent(2001, pos, net.minecraft.world.level.block.Block.getId(state));
      if (drop) state.spawnAfterBreak(this, pos, ItemStack.EMPTY, true, null);
      setBlock(pos, fluid.createLegacyBlock(), 3, limit);
      return true;
    }
    // The motion-blocking heightmap over the scene (a phantom's anchor).
    public BlockPos getHeightmapPos(net.minecraft.world.level.levelgen.Heightmap.Types type, BlockPos pos) {
      int top = getMinY();
      for (var e : blocks.entrySet()) {
        var p = e.getKey();
        if (p.getX() == pos.getX() && p.getZ() == pos.getZ() && type.isOpaque().test(e.getValue()) && p.getY() + 1 > top) top = p.getY() + 1;
      }
      return new BlockPos(pos.getX(), top, pos.getZ());
    }
    // A converted mob is discarded, which untracks it as a waypoint.
    net.minecraft.server.waypoints.ServerWaypointManager waypoints;
    public net.minecraft.server.waypoints.ServerWaypointManager getWaypointManager() {
      if (waypoints == null) waypoints = new net.minecraft.server.waypoints.ServerWaypointManager();
      return waypoints;
    }
    void prepare(Mob m, int index) {
      for (var p : preps) if (p.index == index) {
        p.equipment.forEach((slot, item) -> m.setItemSlot(EquipmentSlot.byName(slot), new ItemStack(BuiltInRegistries.ITEM.getValue(Identifier.parse(item)))));
        if (p.baby) m.setBaby(true);
        if (p.loot) m.setCanPickUpLoot(true);
        if (p.fire > 0) m.setRemainingFireTicks(p.fire);
        // VMC-043b5: an enderman carrying a block.
        for (var flag : p.flags) if (flag.startsWith("carry=") && m instanceof net.minecraft.world.entity.monster.Enderman e)
          e.setCarriedBlock(BuiltInRegistries.BLOCK.getValue(Identifier.parse("minecraft:" + flag.substring(6))).defaultBlockState());
        // An effect it has: `effect=name*ticks*amplifier` (VMC-097j).
        for (var flag : p.flags) if (flag.startsWith("effect=")) {
          var parts = flag.substring(7).split("\\*");
          m.addEffect(new net.minecraft.world.effect.MobEffectInstance(BuiltInRegistries.MOB_EFFECT.get(Identifier.parse("minecraft:" + parts[0])).orElseThrow(),
              Integer.parseInt(parts[1]), Integer.parseInt(parts[2])));
        }
        // VMC-043b4: a lit or charged creeper.
        if (m instanceof net.minecraft.world.entity.monster.Creeper c) {
          if (p.flags.contains("ignited")) c.ignite();
          if (p.flags.contains("powered")) {
            try {
              var powered = (net.minecraft.network.syncher.EntityDataAccessor<Boolean>)MobAiOracle.field(net.minecraft.world.entity.monster.Creeper.class, "DATA_IS_POWERED").get(null);
              c.getEntityData().set(powered, true);
            } catch (Exception e) { throw new RuntimeException(e); }
          }
        }
      }
    }
    void record(Mob m, JsonObject r) throws Exception {
      r.addProperty("type", BuiltInRegistries.ENTITY_TYPE.getKey(m.getType()).toString());
      r.addProperty("removed", m.isRemoved());
      r.addProperty("fire", m.getRemainingFireTicks());
      r.addProperty("health", Float.floatToRawIntBits(m.getHealth()));
      var items = new JsonObject();
      for (var slot : EquipmentSlot.VALUES) {
        var stack = m.getItemBySlot(slot);
        if (stack.isEmpty()) continue;
        var row = new JsonArray(); row.add(BuiltInRegistries.ITEM.getKey(stack.getItem()).toString()); row.add(stack.getDamageValue());
        row.add(Float.floatToRawIntBits(m.getDropChances().byEquipment(slot)));
        items.add(slot.getName(), row);
      }
      r.add("equipment", items);
      r.addProperty("can_pick_up_loot", m.canPickUpLoot());
      if (m instanceof net.minecraft.world.entity.monster.zombie.Zombie z) {
        r.addProperty("converting", z.isUnderWaterConverting()); r.addProperty("frosting", z.isFreezingConverting());
      }
      if (m instanceof net.minecraft.world.entity.monster.skeleton.Skeleton s) r.addProperty("converting", s.isShaking());
      if (m instanceof net.minecraft.world.entity.monster.Creeper c) {
        r.addProperty("swell_dir", c.getSwellDir());
        r.addProperty("swell", MobAiOracle.field(net.minecraft.world.entity.monster.Creeper.class, "swell").getInt(c));
      }
      if (m instanceof net.minecraft.world.entity.monster.spider.Spider s) r.addProperty("climbing", s.isClimbing());
      if (m instanceof net.minecraft.world.entity.monster.Witch w) r.addProperty("drinking", w.isDrinkingPotion());
      if (m instanceof net.minecraft.world.entity.monster.Enderman e) {
        var carried = e.getCarriedBlock();
        if (carried == null) r.add("carried", JsonNull.INSTANCE); else r.addProperty("carried", net.minecraft.world.level.block.Block.getId(carried));
        r.addProperty("creepy", e.isCreepy()); r.addProperty("stared_at", e.hasBeenStaredAt());
      }
    }
    void scene(JsonObject out) {
      out.addProperty("day", day);
      if (melts) out.addProperty("dimension", "the_nether");
      if (MobAiOracle.zombify) out.addProperty("zombify", true);
      var ps = new JsonArray();
      for (var p : preps) {
        var o = new JsonObject(); o.addProperty("index", p.index);
        var e = new JsonObject(); p.equipment.forEach(e::addProperty); o.add("equipment", e);
        o.addProperty("baby", p.baby); o.addProperty("loot", p.loot); o.addProperty("fire", p.fire);
        var f = new JsonArray(); p.flags.stream().sorted().forEach(f::add); o.add("flags", f); ps.add(o);
      }
      out.add("prepare", ps);
    }
  }

  static JsonObject run(Day level, String name, boolean day, List<Prep> preps, List<MobAiOracle.Block> blocks, List<MobAiOracle.Spawn> spawns,
      List<MobAiOracle.Stand> stands, List<MobAiOracle.Hit> hits, List<MobAiOracle.Drop> drops, int ticks) throws Exception {
    level.day = day;
    level.preps = preps;
    var env = net.minecraft.world.attribute.EnvironmentAttributeSystem.builder();
    if (day) env.addConstantLayer(net.minecraft.world.attribute.EnvironmentAttributes.MONSTERS_BURN, v -> true);
    if (level.melts) env.addConstantLayer(net.minecraft.world.attribute.EnvironmentAttributes.SNOW_GOLEM_MELTS, v -> true);
    level.env = env.build();
    return MobAiOracle.run(level, name, blocks, spawns, stands, hits, drops, ticks);
  }

  static JsonObject cases(Day level) throws Exception {
    var stone = Blocks.STONE.defaultBlockState();
    var water = Blocks.WATER.defaultBlockState();
    var floor = MobAiOracle.floor(63, 12, stone);
    var cases = new JsonArray();
    var none = List.<MobAiOracle.Hit>of();
    var noDrops = List.<MobAiOracle.Drop>of();
    // A baby zombie chases a player, faster and smaller.
    cases.add(run(level, "baby_zombie_chase", false, List.of(new Prep(0, Map.of(), true, false, 0)), floor,
        List.of(new MobAiOracle.Spawn("minecraft:zombie", new Vec3(.5, 64, .5), 0, 73L)),
        List.of(new MobAiOracle.Stand(new Vec3(8.5, 64, 4.5), "survival", null)), none, noDrops, 200));
    // By day: one zombie burns in the open, one wears a helmet that wears down,
    // one stands under a roof; a husk never burns.
    var shade = new ArrayList<>(floor);
    shade.addAll(MobAiOracle.box(-10, 67, -10, -6, 67, -6, stone));
    cases.add(run(level, "zombie_daylight", true, List.of(new Prep(1, Map.of("head", "minecraft:iron_helmet"), false, false, 0)), shade,
        List.of(new MobAiOracle.Spawn("minecraft:zombie", new Vec3(.5, 64, .5), 0, 79L),
            new MobAiOracle.Spawn("minecraft:zombie", new Vec3(6.5, 64, -6.5), 90, 83L),
            new MobAiOracle.Spawn("minecraft:zombie", new Vec3(-7.5, 64, -7.5), 180, 89L),
            new MobAiOracle.Spawn("minecraft:husk", new Vec3(7.5, 64, 7.5), 270, 97L)),
        List.of(), none, noDrops, 300));
    // A husk's hits make the player hungry; a burning zombie's may set it alight.
    cases.add(run(level, "husk_hunger", true, List.of(), floor,
        List.of(new MobAiOracle.Spawn("minecraft:husk", new Vec3(.5, 64, .5), 0, 101L)),
        List.of(new MobAiOracle.Stand(new Vec3(3.5, 64, 2.5), "survival", null)), none, noDrops, 160));
    cases.add(run(level, "zombie_fire_hit", false, List.of(new Prep(0, Map.of(), false, false, 2000)), floor,
        List.of(new MobAiOracle.Spawn("minecraft:zombie", new Vec3(.5, 64, .5), 0, 103L)),
        List.of(new MobAiOracle.Stand(new Vec3(2.5, 64, 1.5), "survival", null)), none, noDrops, 200));
    // A zombie villager chases like a zombie.
    cases.add(run(level, "zombie_villager_chase", false, List.of(), floor,
        List.of(new MobAiOracle.Spawn("minecraft:zombie_villager", new Vec3(.5, 64, .5), 0, 107L)),
        List.of(new MobAiOracle.Stand(new Vec3(-6.5, 64, 5.5), "survival", null)), none, noDrops, 200));
    // One that picks up loot takes a sword and a helmet lying beside it.
    cases.add(run(level, "zombie_pickup", false, List.of(new Prep(0, Map.of(), false, true, 0)), floor,
        List.of(new MobAiOracle.Spawn("minecraft:zombie", new Vec3(.5, 64, .5), 0, 109L)),
        List.of(), none, List.of(new MobAiOracle.Drop(new Vec3(1.2, 64, .5), "minecraft:iron_sword", 1),
            new MobAiOracle.Drop(new Vec3(.5, 64, 1.3), "minecraft:golden_helmet", 1)), 40));
    // A husk under water turns into a zombie (as a zombie into a drowned): 600
    // ticks, then 300 more. (The probe's zombie never converts.)
    var pool = new ArrayList<>(floor);
    pool.addAll(MobAiOracle.box(-3, 63, -3, 3, 63, 3, Blocks.AIR.defaultBlockState()));
    pool.addAll(MobAiOracle.box(-3, 60, -3, 3, 60, 3, stone));
    pool.addAll(MobAiOracle.box(-3, 61, -3, 3, 64, 3, water));
    cases.add(run(level, "husk_drowning", false, List.of(), MobAiOracle.scene(pool),
        List.of(new MobAiOracle.Spawn("minecraft:husk", new Vec3(.5, 61, .5), 0, 113L)),
        List.of(), none, noDrops, 901));
    skeletons(level, cases, floor);
    creepersAndSpiders(level, cases, floor);
    endermen(level, cases, floor);
    silverfishAndSlimes(level, cases, floor);
    witches(level, cases, floor);
    phantoms(level, cases, floor);
    golems(level, cases, floor);
    drowned(level, cases, floor);
    frostbites(level, cases, floor);
    jockeys(level, cases, floor);
    spears(level, cases);
    var out = new JsonObject(); out.addProperty("version", Pin.VERSION);
    out.addProperty("server_sha1", Pin.SERVER_SHA1); out.add("cases", cases);
    return out;
  }

  // VMC-043b3: skeletons shooting, in melee, in the sun and freezing; strays and bogged shooting.
  static void skeletons(Day level, JsonArray cases, List<MobAiOracle.Block> floor) throws Exception {
    var stone = Blocks.STONE.defaultBlockState();
    var none = List.<MobAiOracle.Hit>of();
    var noDrops = List.<MobAiOracle.Drop>of();
    var bow = Map.of("mainhand", "minecraft:bow");
    // A skeleton with a bow walks up, circles the player and shoots.
    cases.add(run(level, "skeleton_bow", false, List.of(new Prep(0, bow, false, false, 0)), floor,
        List.of(new MobAiOracle.Spawn("minecraft:skeleton", new Vec3(.5, 64, .5), 0, 127L)),
        List.of(new MobAiOracle.Stand(new Vec3(11.5, 64, 6.5), "survival", null)), none, noDrops, 320));
    // Without a bow it fights in melee.
    cases.add(run(level, "skeleton_melee", false, List.of(), floor,
        List.of(new MobAiOracle.Spawn("minecraft:skeleton", new Vec3(.5, 64, .5), 0, 131L)),
        List.of(new MobAiOracle.Stand(new Vec3(5.5, 64, 3.5), "survival", null)), none, noDrops, 160));
    // By day a burning skeleton flees into the shade of a roof.
    var shade = new ArrayList<>(floor);
    shade.addAll(MobAiOracle.box(-9, 67, -9, -4, 67, -4, stone));
    cases.add(run(level, "skeleton_sun", true, List.of(new Prep(0, bow, false, false, 0)), shade,
        List.of(new MobAiOracle.Spawn("minecraft:skeleton", new Vec3(2.5, 64, 2.5), 0, 137L)),
        List.of(), none, noDrops, 300));
    // A stray's and a bogged's arrows; the bogged draws slower.
    cases.add(run(level, "stray_bogged_bow", false,
        List.of(new Prep(0, bow, false, false, 0), new Prep(1, bow, false, false, 0)), MobAiOracle.floor(63, 20, stone),
        List.of(new MobAiOracle.Spawn("minecraft:stray", new Vec3(-12.5, 64, .5), 0, 139L),
            new MobAiOracle.Spawn("minecraft:bogged", new Vec3(12.5, 64, .5), 0, 149L),
            new MobAiOracle.Spawn("minecraft:parched", new Vec3(.5, 64, 12.5), 0, 151L)),
        List.of(new MobAiOracle.Stand(new Vec3(-12.5, 64, 9.5), "survival", null),
            new MobAiOracle.Stand(new Vec3(12.5, 64, -9.5), "survival", null)), none, noDrops, 240));
    // In powder snow a skeleton shakes and becomes a stray.
    var snow = new ArrayList<>(floor);
    snow.addAll(MobAiOracle.box(-2, 64, -2, 2, 65, 2, Blocks.POWDER_SNOW.defaultBlockState()));
    cases.add(run(level, "skeleton_freezing", false, List.of(), MobAiOracle.scene(snow),
        List.of(new MobAiOracle.Spawn("minecraft:skeleton", new Vec3(.5, 64, .5), 0, 151L)),
        List.of(), none, noDrops, 443));
  }

  /** VMC-046f1: what spawns on what, the rider and the ridden each with its own mind. */
  static void jockeys(Day level, JsonArray cases, List<MobAiOracle.Block> floor) throws Exception {
    var stone = Blocks.STONE.defaultBlockState();
    var none = List.<MobAiOracle.Hit>of();
    var noDrops = List.<MobAiOracle.Drop>of();
    var bow = Map.of("mainhand", "minecraft:bow");
    var rides = Map.<String, Object>of("vehicle", 0);
    var wide = MobAiOracle.floor(63, 20, stone);
    // A skeleton shoots from a spider's back while it steers it, and the spider bites.
    cases.add(run(level, "spider_jockey", false, List.of(new Prep(1, bow, false, false, 0)), wide,
        List.of(new MobAiOracle.Spawn("minecraft:spider", new Vec3(.5, 64, .5), 0, 601L),
            new MobAiOracle.Spawn("minecraft:skeleton", new Vec3(.5, 64, .5), 0, 607L, rides)),
        List.of(new MobAiOracle.Stand(new Vec3(12.5, 64, 7.5), "survival", null)), none, noDrops, 200));
    // Nobody about: the pair wanders.
    cases.add(run(level, "spider_jockey_idle", false, List.of(new Prep(1, bow, false, false, 0)), wide,
        List.of(new MobAiOracle.Spawn("minecraft:spider", new Vec3(.5, 64, .5), 0, 613L),
            new MobAiOracle.Spawn("minecraft:skeleton", new Vec3(.5, 64, .5), 0, 617L, rides)),
        List.of(), none, noDrops, 400));
    // By day the sun sets both of a chicken jockey's apart: only the rider burns.
    for (int i = 0; i < 2; i++)
      cases.add(run(level, i == 0 ? "chicken_jockey" : "chicken_jockey_day", i == 1, List.of(new Prep(1, Map.of(), true, false, 0)), wide,
          List.of(new MobAiOracle.Spawn("minecraft:chicken", new Vec3(.5, 64, .5), 0, 619L + i),
              new MobAiOracle.Spawn("minecraft:zombie", new Vec3(.5, 64, .5), 0, 631L + i, rides)),
          i == 0 ? List.of(new MobAiOracle.Stand(new Vec3(9.5, 64, 5.5), "survival", null)) : List.of(), none, noDrops, 200));
    // A zombified piglin on a strider walks it over lava; a young strider on
    // another shivers no more than that one does.
    var lake = new ArrayList<>(wide);
    lake.addAll(MobAiOracle.box(-20, 63, -20, 4, 63, 20, Blocks.LAVA.defaultBlockState()));
    lake.addAll(MobAiOracle.box(-20, 62, -20, 4, 62, 20, stone));
    cases.add(run(level, "strider_piglin", false, List.of(new Prep(1, Map.of("mainhand", "minecraft:warped_fungus_on_a_stick"), false, false, 0)),
        MobAiOracle.scene(lake),
        List.of(new MobAiOracle.Spawn("minecraft:strider", new Vec3(-3.5, 64, .5), 0, 641L),
            new MobAiOracle.Spawn("minecraft:zombified_piglin", new Vec3(-3.5, 64, .5), 0, 643L, rides)),
        List.of(), none, noDrops, 400));
    cases.add(run(level, "strider_strider", false, List.of(), MobAiOracle.scene(lake),
        List.of(new MobAiOracle.Spawn("minecraft:strider", new Vec3(6.5, 64, .5), 0, 647L),
            new MobAiOracle.Spawn("minecraft:strider", new Vec3(6.5, 64, .5), 0, 653L, rides)),
        List.of(), none, noDrops, 300));
    // A husk on a camel husk goes for a player, a parched behind it shoots.
    cases.add(run(level, "camel_husk_riders", false, List.of(new Prep(2, bow, false, false, 0)), wide,
        List.of(new MobAiOracle.Spawn("minecraft:camel_husk", new Vec3(.5, 64, .5), 0, 659L),
            new MobAiOracle.Spawn("minecraft:husk", new Vec3(.5, 64, .5), 0, 661L, rides),
            new MobAiOracle.Spawn("minecraft:parched", new Vec3(.5, 64, .5), 0, 673L, rides)),
        List.of(new MobAiOracle.Stand(new Vec3(11.5, 64, 8.5), "survival", null)), none, noDrops, 200));
    // A drowned on a zombie nautilus under water, its target on a pillar out of it.
    var water = Blocks.WATER.defaultBlockState();
    var deep = new ArrayList<MobAiOracle.Block>();
    deep.addAll(MobAiOracle.box(-16, 55, -16, 16, 55, 16, stone));
    deep.addAll(MobAiOracle.box(-16, 56, -16, 16, 64, 16, water));
    deep.addAll(MobAiOracle.box(8, 56, 6, 8, 64, 6, stone));
    cases.add(run(level, "drowned_nautilus", false, List.of(new Prep(1, Map.of("mainhand", "minecraft:trident"), false, false, 0)),
        deep,
        List.of(new MobAiOracle.Spawn("minecraft:zombie_nautilus", new Vec3(.5, 60, .5), 0, 677L),
            new MobAiOracle.Spawn("minecraft:drowned", new Vec3(.5, 60, .5), 0, 683L, rides)),
        List.of(new MobAiOracle.Stand(new Vec3(8.5, 65, 6.5), "survival", null)), none, noDrops, 200));
  }

  // VMC-046f3: spears lowered on foot and from a mount, at players and at a golem.
  static void spears(Day level, JsonArray cases) throws Exception {
    var none = List.<MobAiOracle.Hit>of();
    var noDrops = List.<MobAiOracle.Drop>of();
    var spear = Map.of("mainhand", "minecraft:iron_spear");
    var rides = Map.<String, Object>of("vehicle", 0);
    var wide = MobAiOracle.floor(63, 30, Blocks.STONE.defaultBlockState());
    var far = List.of(new MobAiOracle.Stand(new Vec3(14.5, 64, 8.5), "survival", null));
    cases.add(run(level, "zombie_spear", false, List.of(new Prep(0, spear, false, false, 0)), wide,
        List.of(new MobAiOracle.Spawn("minecraft:zombie", new Vec3(.5, 64, .5), 0, 691L)), far, none, noDrops, 700));
    cases.add(run(level, "zombie_horse_spear", false, List.of(new Prep(1, spear, false, false, 0)), wide,
        List.of(new MobAiOracle.Spawn("minecraft:zombie_horse", new Vec3(.5, 64, .5), 0, 701L),
            new MobAiOracle.Spawn("minecraft:zombie", new Vec3(.5, 64, .5), 0, 709L, rides)), far, none, noDrops, 700));
    cases.add(run(level, "camel_husk_spear", false, List.of(new Prep(1, spear, false, false, 0), new Prep(2, Map.of("mainhand", "minecraft:bow"), false, false, 0)), wide,
        List.of(new MobAiOracle.Spawn("minecraft:camel_husk", new Vec3(.5, 64, .5), 0, 719L),
            new MobAiOracle.Spawn("minecraft:husk", new Vec3(.5, 64, .5), 0, 727L, rides),
            new MobAiOracle.Spawn("minecraft:parched", new Vec3(.5, 64, .5), 0, 733L, rides)), far, none, noDrops, 700));
    // A golem takes what the charge deals and kills the rider (in no village),
    // which dies on its horse.
    level.poi = VillageOracle.poiManager(level);
    cases.add(run(level, "zombie_horse_spear_golem", false, List.of(new Prep(1, spear, false, false, 0)), wide,
        List.of(new MobAiOracle.Spawn("minecraft:zombie_horse", new Vec3(.5, 64, .5), 0, 739L),
            new MobAiOracle.Spawn("minecraft:zombie", new Vec3(.5, 64, .5), 0, 743L, rides),
            new MobAiOracle.Spawn("minecraft:iron_golem", new Vec3(12.5, 64, 6.5), 0, 751L)), List.of(), none, noDrops, 92));
    level.poi = null;
  }

  // VMC-043b4: creepers swelling and exploding (lit, charged), spiders leaping, climbing and shying from light.
  static void creepersAndSpiders(Day level, JsonArray cases, List<MobAiOracle.Block> floor) throws Exception {
    var stone = Blocks.STONE.defaultBlockState();
    var none = List.<MobAiOracle.Hit>of();
    var noDrops = List.<MobAiOracle.Drop>of();
    // A creeper walks up to the player, swells and explodes.
    cases.add(run(level, "creeper_explodes", false, List.of(), floor,
        List.of(new MobAiOracle.Spawn("minecraft:creeper", new Vec3(.5, 64, .5), 0, 157L)),
        List.of(new MobAiOracle.Stand(new Vec3(6.5, 64, 4.5), "survival", null)), none, noDrops, 86));
    // A lit creeper and a charged one explode with no target, the charged one twice as hard.
    cases.add(run(level, "creeper_lit_charged", false,
        List.of(new Prep(0, Map.of(), false, false, 0, Set.of("ignited")), new Prep(1, Map.of(), false, false, 0, Set.of("ignited", "powered"))),
        floor, List.of(new MobAiOracle.Spawn("minecraft:creeper", new Vec3(-5.5, 64, .5), 0, 163L),
            new MobAiOracle.Spawn("minecraft:creeper", new Vec3(5.5, 64, .5), 0, 167L)),
        List.of(), none, noDrops, 30));
    // One with effects leaves them in a cloud (VMC-097j).
    cases.add(run(level, "creeper_cloud", false,
        List.of(new Prep(0, Map.of(), false, false, 0, Set.of("ignited", "effect=fire_resistance*2000*0", "effect=night_vision*700*1"))),
        floor, List.of(new MobAiOracle.Spawn("minecraft:creeper", new Vec3(.5, 64, .5), 0, 169L)), List.of(), none, noDrops, 30));
    // Zombies, drowned and skeletons hunt baby turtles on land, not a grown one nor one in water (VMC-097j).
    var pool = new ArrayList<>(MobAiOracle.floor(62, 14, stone));
    pool.addAll(MobAiOracle.box(-14, 63, -14, 14, 63, 14, stone));
    pool.addAll(MobAiOracle.box(3, 63, -3, 5, 63, 3, Blocks.WATER.defaultBlockState()));
    for (var hunter : List.of("minecraft:zombie", "minecraft:drowned", "minecraft:skeleton")) {
      var turtles = new ArrayList<MobAiOracle.Spawn>(List.of(new MobAiOracle.Spawn(hunter, new Vec3(.5, 64, .5), 0, 193L),
          new MobAiOracle.Spawn("minecraft:turtle", new Vec3(.5, 64, 3.5), 0, 197L, Map.of("no_ai", true, "turtle_home", new int[] {0, 64, 3})),
          new MobAiOracle.Spawn("minecraft:turtle", new Vec3(4.5, 63, .5), 0, 199L, Map.of("no_ai", true, "baby", true, "turtle_home", new int[] {4, 63, 0}))));
      cases.add(run(level, "leaves_turtles_" + hunter.substring(10), false, List.of(), MobAiOracle.scene(pool), turtles, List.of(), none, noDrops, 80));
      turtles.add(new MobAiOracle.Spawn("minecraft:turtle", new Vec3(-8.5, 64, .5), 0, 211L, Map.of("no_ai", true, "baby", true, "turtle_home", new int[] {-8, 64, 0})));
      cases.add(run(level, "hunts_turtle_" + hunter.substring(10), false, List.of(), MobAiOracle.scene(pool), turtles, List.of(), none, noDrops, 80));
    }
    // A spider runs at the player, leaps and bites; a cave spider's bite poisons.
    cases.add(run(level, "spider_leap", false, List.of(), floor,
        List.of(new MobAiOracle.Spawn("minecraft:spider", new Vec3(.5, 64, .5), 0, 173L)),
        List.of(new MobAiOracle.Stand(new Vec3(7.5, 64, 3.5), "survival", null)), none, noDrops, 200));
    cases.add(run(level, "cave_spider_bite", false, List.of(), floor,
        List.of(new MobAiOracle.Spawn("minecraft:cave_spider", new Vec3(.5, 64, .5), 0, 179L)),
        List.of(new MobAiOracle.Stand(new Vec3(4.5, 64, 2.5), "survival", null)), none, noDrops, 160));
    // A spider climbs a wall to the player on top of it.
    var wall = new ArrayList<>(floor);
    wall.addAll(MobAiOracle.box(4, 64, -6, 6, 67, 6, stone));
    cases.add(run(level, "spider_climbs", false, List.of(), MobAiOracle.scene(wall),
        List.of(new MobAiOracle.Spawn("minecraft:spider", new Vec3(.5, 64, .5), 270, 181L)),
        List.of(new MobAiOracle.Stand(new Vec3(5.5, 68, .5), "survival", null)), none, noDrops, 160));
    // By day a spider leaves the player alone.
    cases.add(run(level, "spider_day", true, List.of(), floor,
        List.of(new MobAiOracle.Spawn("minecraft:spider", new Vec3(.5, 64, .5), 0, 191L)),
        List.of(new MobAiOracle.Stand(new Vec3(5.5, 64, 2.5), "survival", null)), none, noDrops, 200));
  }

  // VMC-043b5: endermen staring back, picking up and putting down blocks, and leaving the sun.
  static void endermen(Day level, JsonArray cases, List<MobAiOracle.Block> floor) throws Exception {
    var none = List.<MobAiOracle.Hit>of();
    var noDrops = List.<MobAiOracle.Drop>of();
    // A player stares at an enderman eight blocks away; one with a carved
    // pumpkin does not anger it; one staring from three blocks makes it
    // teleport (on a floor wide enough for some of its tries to land).
    var enderEye = new Vec3(.5, 64 + 2.55F, .5);
    var wide = MobAiOracle.floor(63, 32, Blocks.STONE.defaultBlockState());
    for (var scene : List.of("enderman_stare", "enderman_pumpkin", "enderman_stare_close")) {
      boolean pumpkin = scene.equals("enderman_pumpkin"), close = scene.equals("enderman_stare_close");
      var at = new Vec3(close ? 3.5 : 8.5, 64, .5);
      var eye = at.add(0, 1.62F, 0);
      var d = enderEye.subtract(eye);
      float yaw = (float)(Math.atan2(d.z, d.x) * 180.0 / Math.PI) - 90.0F;
      float pitch = (float)(-(Math.atan2(d.y, Math.sqrt(d.x * d.x + d.z * d.z)) * 180.0 / Math.PI));
      cases.add(run(level, scene, false, List.of(), close ? wide : floor,
          List.of(new MobAiOracle.Spawn("minecraft:enderman", new Vec3(.5, 64, .5), 90, 211L)),
          List.of(new MobAiOracle.Stand(at, "survival", null, pumpkin ? "minecraft:carved_pumpkin" : null, yaw, pitch)),
          none, noDrops, 200));
    }
    // Flowers on grass around an enderman: it picks one up.
    var grass = Blocks.GRASS_BLOCK.defaultBlockState();
    var meadow = new ArrayList<>(MobAiOracle.floor(63, 12, grass));
    for (int x = -2; x <= 2; x += 2) for (int z = -2; z <= 2; z += 2)
      if (x != 0 || z != 0) meadow.add(new MobAiOracle.Block(x, 64, z, Blocks.POPPY.defaultBlockState()));
    cases.add(run(level, "enderman_take", false, List.of(), meadow,
        List.of(new MobAiOracle.Spawn("minecraft:enderman", new Vec3(.5, 64, .5), 0, 223L)),
        List.of(), none, noDrops, 200));
    // One carrying a block puts it down.
    cases.add(run(level, "enderman_place", false, List.of(new Prep(0, Map.of(), false, false, 0, Set.of("carry=grass_block"))), floor,
        List.of(new MobAiOracle.Spawn("minecraft:enderman", new Vec3(.5, 64, .5), 0, 251L)),
        List.of(), none, noDrops, 160));
    // By day under the open sky, after half a minute it teleports away.
    cases.add(run(level, "enderman_day", true, List.of(), wide,
        List.of(new MobAiOracle.Spawn("minecraft:enderman", new Vec3(.5, 64, .5), 0, 229L)),
        List.of(), none, noDrops, 660));
  }


  // VMC-043b6: silverfish chasing, slipping into stone and waking friends; slimes hopping and touching.
  static void silverfishAndSlimes(Day level, JsonArray cases, List<MobAiOracle.Block> floor) throws Exception {
    var none = List.<MobAiOracle.Hit>of();
    var noDrops = List.<MobAiOracle.Drop>of();
    var stone = Blocks.STONE.defaultBlockState();
    cases.add(run(level, "silverfish_chase", false, List.of(), floor,
        List.of(new MobAiOracle.Spawn("minecraft:silverfish", new Vec3(.5, 64, .5), 0, 241L)),
        List.of(new MobAiOracle.Stand(new Vec3(6.5, 64, 2.5), "survival", null)), none, noDrops, 160));
    // Alone between stone walls it slips into one.
    var walls = new ArrayList<>(floor);
    walls.addAll(MobAiOracle.box(-2, 64, -2, 2, 65, -2, stone));
    walls.addAll(MobAiOracle.box(-2, 64, 2, 2, 65, 2, stone));
    cases.add(run(level, "silverfish_merge", false, List.of(), MobAiOracle.scene(walls),
        List.of(new MobAiOracle.Spawn("minecraft:silverfish", new Vec3(.5, 64, .5), 0, 251L)),
        List.of(), none, noDrops, SILVERFISH_MERGE_TICKS));
    // Hit, it wakes the infested blocks around it.
    var nest = new ArrayList<>(floor);
    for (int x = -4; x <= 4; x += 2) nest.add(new MobAiOracle.Block(x, 64, 4, Blocks.INFESTED_STONE.defaultBlockState()));
    nest.add(new MobAiOracle.Block(-3, 64, -3, Blocks.INFESTED_COBBLESTONE.defaultBlockState()));
    cases.add(run(level, "silverfish_wake", false, List.of(), MobAiOracle.scene(nest),
        List.of(new MobAiOracle.Spawn("minecraft:silverfish", new Vec3(.5, 64, .5), 0, 257L)),
        List.of(new MobAiOracle.Stand(new Vec3(2.5, 64, .5), "survival", null)),
        List.of(new MobAiOracle.Hit(5, 0, 0, 1.0F)), noDrops, 80));
    // Slimes: a big one hops at the player and hurts it at a touch; the smallest does not.
    cases.add(run(level, "slime_attack", false, List.of(), floor,
        List.of(new MobAiOracle.Spawn("minecraft:slime", new Vec3(.5, 64, .5), 0, 263L, Map.<String, Object>of("size", 4)),
            new MobAiOracle.Spawn("minecraft:slime", new Vec3(-4.5, 64, .5), 0, 269L, Map.<String, Object>of("size", 1))),
        List.of(new MobAiOracle.Stand(new Vec3(5.5, 64, 3.5), "survival", null)),
        List.of(new MobAiOracle.Hit(120, 0, 0, 1.0F)), noDrops, 240));
  }

  static final int SILVERFISH_MERGE_TICKS = 101;

  // VMC-043b2: drowned on land and in water.
  static void drowned(Day level, JsonArray cases, List<MobAiOracle.Block> floor) throws Exception {
    var noDrops = List.<MobAiOracle.Drop>of();
    var none = List.<MobAiOracle.Hit>of();
    var stone = Blocks.STONE.defaultBlockState();
    var water = Blocks.WATER.defaultBlockState();
    // At night on land it chases and hits the player.
    cases.add(run(level, "drowned_chase", false, List.of(), floor,
        List.of(new MobAiOracle.Spawn("minecraft:drowned", new Vec3(.5, 64, .5), 0, 291L)),
        List.of(new MobAiOracle.Stand(new Vec3(6.5, 64, 2.5), "survival", null)), none, noDrops, 160));
    // By day on land it heads for the water beside it (and burns).
    var shore = new ArrayList<>(MobAiOracle.floor(62, 12, stone));
    shore.addAll(MobAiOracle.box(-12, 63, -12, 12, 63, 12, stone));
    shore.addAll(MobAiOracle.box(4, 63, -4, 10, 63, 4, water));
    cases.add(run(level, "drowned_day", true, List.of(), MobAiOracle.scene(shore),
        List.of(new MobAiOracle.Spawn("minecraft:drowned", new Vec3(-2.5, 64, .5), 0, 293L)),
        List.of(), none, noDrops, 200));
    // At night deep under water it swims up toward the surface.
    var deep = new ArrayList<>(MobAiOracle.floor(45, 12, stone));
    deep.addAll(MobAiOracle.box(-12, 46, -12, 12, 62, 12, water));
    cases.add(run(level, "drowned_swim_up", false, List.of(), MobAiOracle.scene(deep),
        List.of(new MobAiOracle.Spawn("minecraft:drowned", new Vec3(.5, 50, .5), 0, 307L)),
        List.of(), none, noDrops, 200));
    // At night in shallow water near the shore it goes ashore.
    var beach = new ArrayList<>(MobAiOracle.floor(59, 12, stone));
    beach.addAll(MobAiOracle.box(-12, 60, -12, 12, 62, 12, water));
    beach.addAll(MobAiOracle.box(4, 60, -12, 12, 62, 12, stone));
    cases.add(run(level, "drowned_beach", false, List.of(), MobAiOracle.scene(beach),
        List.of(new MobAiOracle.Spawn("minecraft:drowned", new Vec3(.5, 60, .5), 0, 311L)),
        List.of(), none, noDrops, 300));
    // A zombie walks to a turtle egg and stamps it out.
    var nest = new ArrayList<>(floor);
    nest.add(new MobAiOracle.Block(5, 64, 3, Blocks.TURTLE_EGG.defaultBlockState()));
    // (Cut where the egg goes: the check's physics keeps its blocks.)
    cases.add(run(level, "zombie_turtle_egg", false, List.of(), MobAiOracle.scene(nest),
        List.of(new MobAiOracle.Spawn("minecraft:zombie", new Vec3(.5, 64, .5), 0, 317L)),
        List.of(), none, noDrops, 151));
    // One with a trident throws it at the player.
    cases.add(run(level, "drowned_trident", false, List.of(new Prep(0, Map.of("mainhand", "minecraft:trident"), false, false, 0)), floor,
        List.of(new MobAiOracle.Spawn("minecraft:drowned", new Vec3(.5, 64, .5), 0, 313L)),
        List.of(new MobAiOracle.Stand(new Vec3(8.5, 64, 2.5), "survival", null)), none, noDrops, 160));
  }

  // VMC-110e: frostbites fighting and throwing ice balls, burning, and what freezing and water make of the zombies.
  static void frostbites(Day level, JsonArray cases, List<MobAiOracle.Block> floor) throws Exception {
    var none = List.<MobAiOracle.Hit>of();
    var noDrops = List.<MobAiOracle.Drop>of();
    var stone = Blocks.STONE.defaultBlockState();
    var ball = Map.of("mainhand", "minecraft:ice_ball");
    var frostbite = new MobAiOracle.Spawn("minecraft:frostbite", new Vec3(.5, 64, .5), 0, 401L);
    // With an empty hand it fights as a zombie; its hits freeze.
    cases.add(run(level, "frostbite_melee", false, List.of(), floor, List.of(frostbite),
        List.of(new MobAiOracle.Stand(new Vec3(6.5, 64, 2.5), "survival", null)), none, noDrops, 200));
    // With an ice ball it walks up and throws, standing where it can; near by it hits.
    var wide = MobAiOracle.floor(63, 20, stone);
    for (double x : new double[] {2.5, 8.5, 17.5})
      cases.add(run(level, "frostbite_throws_" + (int)x, false, List.of(new Prep(0, ball, false, false, 0)), wide, List.of(frostbite),
          List.of(new MobAiOracle.Stand(new Vec3(x, 64, 3.5), "survival", null)), none, noDrops, 300));
    cases.add(run(level, "frostbite_baby", false, List.of(new Prep(0, ball, true, false, 0)), wide,
        List.of(new MobAiOracle.Spawn("minecraft:frostbite", new Vec3(.5, 64, .5), 0, 409L)),
        List.of(new MobAiOracle.Stand(new Vec3(12.5, 64, 3.5), "survival", null)), none, noDrops, 300));
    // The sun burns it, and it takes an ice ball that lies about.
    cases.add(run(level, "frostbite_day", true, List.of(new Prep(0, Map.of(), false, true, 0)), floor,
        List.of(new MobAiOracle.Spawn("minecraft:frostbite", new Vec3(.5, 64, .5), 0, 419L)),
        List.of(), none, List.of(new MobAiOracle.Drop(new Vec3(1.2, 64, .5), "minecraft:ice_ball", 3)), 120));
    // Under water it becomes a zombie.
    var pool = new ArrayList<>(floor);
    pool.addAll(MobAiOracle.box(-3, 63, -3, 3, 63, 3, Blocks.AIR.defaultBlockState()));
    pool.addAll(MobAiOracle.box(-3, 60, -3, 3, 60, 3, stone));
    pool.addAll(MobAiOracle.box(-3, 61, -3, 3, 64, 3, Blocks.WATER.defaultBlockState()));
    cases.add(run(level, "frostbite_drowning", false, List.of(), MobAiOracle.scene(pool),
        List.of(new MobAiOracle.Spawn("minecraft:frostbite", new Vec3(.5, 61, .5), 0, 421L)), List.of(), none, noDrops, 901));
    // In powder snow a zombie becomes a frostbite, a husk and a drowned a zombie; leather boots prevent it.
    var pit = new ArrayList<>(MobAiOracle.floor(61, 8, stone));
    pit.addAll(MobAiOracle.box(-3, 62, -3, 3, 66, 3, stone));
    pit.addAll(MobAiOracle.box(-2, 62, -2, 2, 65, 2, Blocks.POWDER_SNOW.defaultBlockState()));
    pit.addAll(MobAiOracle.box(-2, 66, -2, 2, 66, 2, Blocks.AIR.defaultBlockState()));
    long seed = 431L;
    for (var type : List.of("husk", "drowned", "zombie", "frostbite"))
      cases.add(run(level, type + "_freezing", false, List.of(), MobAiOracle.scene(pit),
          List.of(new MobAiOracle.Spawn("minecraft:" + type, new Vec3(.5, 62, .5), 0, seed += 2)), List.of(), none, noDrops, 445));
    cases.add(run(level, "husk_warm", false, List.of(new Prep(0, Map.of("feet", "minecraft:leather_boots"), false, false, 0)), MobAiOracle.scene(pit),
        List.of(new MobAiOracle.Spawn("minecraft:husk", new Vec3(.5, 62, .5), 0, 443L)), List.of(), none, noDrops, 460));
  }

  // VMC-043m1: snow golems, which leave snow and throw snowballs at monsters.
  static void golems(Day level, JsonArray cases, List<MobAiOracle.Block> floor) throws Exception {
    var none = List.<MobAiOracle.Hit>of();
    var noDrops = List.<MobAiOracle.Drop>of();
    cases.add(run(level, "snow_golem_idle", false, List.of(), floor,
        List.of(new MobAiOracle.Spawn("minecraft:snow_golem", new Vec3(.5, 64, .5), 0, 331L)),
        List.of(new MobAiOracle.Stand(new Vec3(3.5, 64, 2.5), "survival", null)), none, noDrops, 400));
    // One zombie stands within its reach, one it has to walk up to; ice holds no snow.
    var ice = new ArrayList<>(MobAiOracle.floor(63, 20, Blocks.STONE.defaultBlockState()));
    ice.addAll(MobAiOracle.box(-3, 63, -3, 3, 63, 0, Blocks.PACKED_ICE.defaultBlockState()));
    for (int x : new int[] {6, 15})
      cases.add(run(level, "snow_golem_throws_" + x, false, List.of(), MobAiOracle.scene(ice),
          List.of(new MobAiOracle.Spawn("minecraft:snow_golem", new Vec3(.5, 64, .5), 0, 337L + x),
              new MobAiOracle.Spawn("minecraft:zombie", new Vec3(x + .5, 64, 2.5), 0, 347L, Map.of("no_ai", true))),
          List.of(), none, noDrops, 200));
    level.melts = true;
    cases.add(run(level, "snow_golem_melts", false, List.of(), floor,
        List.of(new MobAiOracle.Spawn("minecraft:snow_golem", new Vec3(.5, 64, .5), 0, 359L)), List.of(), none, noDrops, 45));
    // It leaves its snow while it dies too: in the air, and where it lands (VMC-097d).
    cases.add(run(level, "snow_golem_melted", false, List.of(), floor,
        List.of(new MobAiOracle.Spawn("minecraft:snow_golem", new Vec3(.5, 76, .5), 0, 367L)),
        List.of(new MobAiOracle.Stand(new Vec3(3.5, 76, .5), "survival", null)),
        List.of(new MobAiOracle.Hit(2, 0, 0, 3.0F)), noDrops, 45));
    level.melts = false;
    // Struck by the one it fights.
    cases.add(run(level, "snow_golem_fight", false, List.of(), floor,
        List.of(new MobAiOracle.Spawn("minecraft:snow_golem", new Vec3(.5, 64, .5), 0, 349L),
            new MobAiOracle.Spawn("minecraft:zombie", new Vec3(8.5, 64, .5), 0, 353L)),
        List.of(new MobAiOracle.Stand(new Vec3(-6.5, 64, 2.5), "survival", null)), none, noDrops, 200));
  }

  // VMC-043b6: phantoms circling and swooping at a player.
  static void phantoms(Day level, JsonArray cases, List<MobAiOracle.Block> floor) throws Exception {
    var noDrops = List.<MobAiOracle.Drop>of();
    cases.add(run(level, "phantom_circle", false, List.of(), floor,
        List.of(new MobAiOracle.Spawn("minecraft:phantom", new Vec3(.5, 80, .5), 0, 281L)),
        List.of(), List.of(), noDrops, 200));
    cases.add(run(level, "phantom_swoop", false, List.of(), MobAiOracle.floor(63, 24, Blocks.STONE.defaultBlockState()),
        List.of(new MobAiOracle.Spawn("minecraft:phantom", new Vec3(.5, 84, .5), 0, 283L)),
        List.of(new MobAiOracle.Stand(new Vec3(6.5, 64, 2.5), "survival", null)), List.of(), noDrops, 400));
  }

  // VMC-043b6: witches throwing potions at a player and drinking theirs.
  static void witches(Day level, JsonArray cases, List<MobAiOracle.Block> floor) throws Exception {
    var noDrops = List.<MobAiOracle.Drop>of();
    // A player thirteen blocks away: it drinks swiftness, walks up and throws slowness, then poison.
    cases.add(run(level, "witch_throws", false, List.of(), MobAiOracle.floor(63, 20, Blocks.STONE.defaultBlockState()),
        List.of(new MobAiOracle.Spawn("minecraft:witch", new Vec3(.5, 64, .5), 0, 271L)),
        List.of(new MobAiOracle.Stand(new Vec3(13.5, 64, .5), "survival", null)), List.of(), noDrops, 300));
    // Burning, it drinks fire resistance; hit, it may drink healing.
    cases.add(run(level, "witch_drinks", false, List.of(new Prep(0, Map.of(), false, false, 200)), floor,
        List.of(new MobAiOracle.Spawn("minecraft:witch", new Vec3(.5, 64, .5), 0, 277L)),
        List.of(new MobAiOracle.Stand(new Vec3(3.5, 64, .5), "creative", null)),
        List.of(new MobAiOracle.Hit(60, 0, 0, 4.0F)), noDrops, 200));
  }

  static String bits(double d) { return MobAiOracle.bits(d); }

  static long seed(net.minecraft.util.RandomSource random) throws Exception {
    var field = MobAiOracle.field(net.minecraft.world.level.levelgen.LegacyRandomSource.class, "seed");
    return ((java.util.concurrent.atomic.AtomicLong)field.get(random)).get();
  }

  static String id(Holder<?> h) { return h.unwrapKey().orElseThrow().identifier().toString(); }

  // ---- facts ----

  // VMC-037p: scripts of `addEffect` (["add", id, ticks, amplifier, flags]:
  // ambient 1, visible 2, icon 4), `removeEffect`, `removeAllEffects`,
  // `setHealth` and `tickEffects` on a fresh mob, with its effects, health,
  // maximum, absorption and movement speed after each.
  static final String[][] EFFECT_TYPES = {
    {"minecraft:zombie", "speeds"}, {"minecraft:zombie", "health_boost"}, {"minecraft:zombie", "absorption"},
    {"minecraft:zombie", "undead"}, {"minecraft:skeleton", "undead"}, {"minecraft:cow", "undead"},
    {"minecraft:spider", "immune"}, {"minecraft:cave_spider", "immune"}, {"minecraft:wither_skeleton", "immune"},
    {"minecraft:silverfish", "immune"}, {"minecraft:slime", "immune"}, {"minecraft:zombie", "immune"},
  };

  static int[][] effectScript(String type, String name) {
    int row0Health = type.equals("minecraft:cow") ? 4 : 10;
    int speed = 0, slowness = 1, health = 5, harm = 6, regeneration = 9, poison = 18, wither = 19, boost = 20,
        absorption = 21, weaving = 36, oozing = 37, infested = 38;
    return switch (name) {
      case "speeds" -> new int[][] {{0, speed, 100, 0, 6}, {4, 40}, {0, speed, 30, 2, 6}, {4, 35}, {0, slowness, 20, 1, 2},
          {4, 30}, {0, speed, 10, 1, 7}, {0, speed, 50, 1, 0}, {4, 60}};
      case "health_boost" -> new int[][] {{0, boost, 200, 1, 6}, {3, 28}, {4, 1}, {3, 28}, {1, boost}, {0, boost, 100, 0, 6},
          {4, 1}, {3, 24}, {0, boost, 300, 2, 6}, {4, 2}, {3, 40}, {4, 98}, {4, 3}, {2}};
      case "absorption" -> new int[][] {{0, absorption, 100, 1, 6}, {0, absorption, 100, 0, 6}, {4, 3}, {1, absorption},
          {0, absorption, 3, 0, 6}, {4, 5}, {0, absorption, 40, 2, 6}, {2}};
      // One hurt each: the hurt cooldown is not part of this.
      case "undead" -> new int[][] {{3, row0Health}, {0, health, 1, 0, 6}, {4, 1}, {0, harm, 1, 1, 6}, {4, 1}, {4, 3}};
      case "immune" -> new int[][] {{0, poison, 100, 0, 6}, {0, regeneration, 100, 0, 6}, {0, wither, 100, 0, 6},
          {0, infested, 100, 0, 6}, {0, oozing, 100, 0, 6}, {0, weaving, 100, 0, 6}, {2}};
      default -> throw new IllegalArgumentException(name);
    };
  }

  // VMC-037p: the draws of `WeavingMobEffect.spawnCobwebsRandomlyAround`
  // (its count, then `BlockPos.randomInCube(random, 15, pos, 1)`),
  // `WindChargedMobEffect.onMobRemoved`'s strength and
  // `InfestedMobEffect.onMobHurt`'s silverfish motion along a zombie's look,
  // each from an entity random seeded alike.
  static JsonObject removal(Level level) {
    var weaving = new JsonArray(); var wind = new JsonArray(); var infested = new JsonArray();
    var zombie = MobAiOracle.mob("minecraft:zombie", level);
    var at = new BlockPos(5, 64, -3);
    float[][] looks = {{0, 0}, {30.5f, -135.25f}, {-89.9f, 270f}, {12f, 45f}};
    // Seeds from a master random: neighbouring seeds begin alike.
    var seeds = new java.util.Random(370);
    for (int n = 0; n < 200; n++) {
      long seed = seeds.nextLong();
      var r = net.minecraft.util.RandomSource.create(seed);
      var row = new JsonObject(); row.addProperty("seed", seed);
      row.addProperty("count", net.minecraft.util.Mth.randomBetweenInclusive(r, 2, 3));
      var cells = new JsonArray();
      for (var p : BlockPos.randomInCube(r, 15, at, 1)) { var c = new JsonArray(); c.add(p.getX()); c.add(p.getY()); c.add(p.getZ()); cells.add(c); }
      row.add("cells", cells); weaving.add(row);
      r = net.minecraft.util.RandomSource.create(seed);
      var w = new JsonObject(); w.addProperty("seed", seed); w.addProperty("strength", (double)(3.0F + r.nextFloat() * 2.0F)); wind.add(w);
      for (var look : looks) {
        zombie.setXRot(look[0]); zombie.setYRot(look[1]);
        r = net.minecraft.util.RandomSource.create(seed);
        var row2 = new JsonObject(); row2.addProperty("seed", seed); row2.addProperty("pitch", look[0]); row2.addProperty("yaw", look[1]);
        var vs = new JsonArray();
        if (r.nextFloat() <= 0.1F) {
          int count = net.minecraft.util.Mth.randomBetweenInclusive(r, 1, 2);
          for (int i = 0; i < count; i++) {
            float angle = net.minecraft.util.Mth.randomBetween(r, (float)(-Math.PI / 2), (float)(Math.PI / 2));
            var v = zombie.getLookAngle().toVector3f().mul(0.3F).mul(1.0F, 1.5F, 1.0F).rotateY(angle);
            var c = new JsonArray(); c.add((double)v.x); c.add((double)v.y); c.add((double)v.z); vs.add(c);
          }
        }
        row2.add("velocities", vs); infested.add(row2);
      }
    }
    var out = new JsonObject(); out.add("weaving", weaving); out.add("wind", wind); out.add("infested", infested);
    out.add("at", new Gson().toJsonTree(new int[] {at.getX(), at.getY(), at.getZ()}));
    return out;
  }

  static JsonArray effects(Level level) throws Exception {
    var tick = LivingEntity.class.getDeclaredMethod("tickEffects"); tick.setAccessible(true);
    var hidden = net.minecraft.world.effect.MobEffectInstance.class.getDeclaredField("hiddenEffect"); hidden.setAccessible(true);
    var out = new JsonArray();
    for (var row : EFFECT_TYPES) {
      var m = MobAiOracle.mob(row[0], level);
      var ops = new JsonArray(); var states = new JsonArray();
      for (var op : effectScript(row[0], row[1])) {
        boolean changed = false;
        switch (op[0]) {
          case 0 -> changed = m.addEffect(new net.minecraft.world.effect.MobEffectInstance(BuiltInRegistries.MOB_EFFECT.get(op[1]).orElseThrow(),
              op[2], op[3], (op[4] & 1) != 0, (op[4] & 2) != 0, (op[4] & 4) != 0));
          case 1 -> changed = m.removeEffect(BuiltInRegistries.MOB_EFFECT.get(op[1]).orElseThrow());
          case 2 -> changed = m.removeAllEffects();
          case 3 -> m.setHealth(op[1]);
          case 4 -> { for (int i = 0; i < op[1]; i++) { m.tickCount++; tick.invoke(m); } }
          default -> throw new IllegalArgumentException("op " + op[0]);
        }
        var o = new JsonArray(); for (int v : op) o.add(v); ops.add(o);
        var state = new JsonObject(); state.addProperty("changed", changed);
        var effects = new JsonArray();
        var active = new ArrayList<>(m.getActiveEffects());
        active.sort(Comparator.comparingInt(e -> BuiltInRegistries.MOB_EFFECT.getId(e.getEffect().value())));
        for (var e : active) {
          var entry = new JsonArray(); entry.add(BuiltInRegistries.MOB_EFFECT.getId(e.getEffect().value()));
          var rungs = new JsonArray();
          for (var r = e; r != null; r = (net.minecraft.world.effect.MobEffectInstance)hidden.get(r)) {
            var rung = new JsonArray(); rung.add(r.getDuration()); rung.add(r.getAmplifier()); rung.add(r.isAmbient());
            rung.add(r.isVisible()); rung.add(r.showIcon()); rungs.add(rung);
          }
          entry.add(rungs); effects.add(entry);
        }
        state.add("effects", effects);
        state.addProperty("health", m.getHealth()); state.addProperty("maximum", m.getMaxHealth());
        state.addProperty("absorption", m.getAbsorptionAmount());
        state.addProperty("speed", m.getAttributeValue(Attributes.MOVEMENT_SPEED));
        states.add(state);
      }
      var c = new JsonObject(); c.addProperty("type", row[0]); c.addProperty("script", row[1]);
      c.add("ops", ops); c.add("states", states); out.add(c);
    }
    return out;
  }

  static JsonObject facts(Level level, HolderLookup.Provider lookup, net.minecraft.server.packs.resources.ResourceManager resources) throws Exception {
    var out = new JsonObject(); out.addProperty("version", Pin.VERSION);
    out.addProperty("server_sha1", Pin.SERVER_SHA1);
    // `Mob.getEquipmentForSlot` by slot and armour material (0 leather .. 5 diamond).
    var armour = new JsonObject();
    for (var slot : List.of(EquipmentSlot.HEAD, EquipmentSlot.CHEST, EquipmentSlot.LEGS, EquipmentSlot.FEET)) {
      var row = new JsonArray();
      for (int type = 0; type <= 5; type++) row.add(BuiltInRegistries.ITEM.getKey(Mob.getEquipmentForSlot(slot, type)).toString());
      armour.add(slot.getName(), row);
    }
    out.add("armour", armour);
    out.addProperty("drop_chance", Float.floatToRawIntBits(DropChances.DEFAULT_EQUIPMENT_DROP_CHANCE));
    // The spawn equipment's enchantments (`VanillaEnchantmentProviders.MOB_SPAWN_EQUIPMENT`).
    var provider = (net.minecraft.world.item.enchantment.providers.EnchantmentsByCostWithDifficulty)lookup
        .lookupOrThrow(Registries.ENCHANTMENT_PROVIDER)
        .getOrThrow(net.minecraft.world.item.enchantment.providers.VanillaEnchantmentProviders.MOB_SPAWN_EQUIPMENT).value();
    var enchanting = new JsonObject();
    enchanting.addProperty("min_cost", provider.minCost()); enchanting.addProperty("max_cost_span", provider.maxCostSpan());
    enchanting.addProperty("tag", provider.enchantments().unwrapKey().orElseThrow().location().toString());
    out.add("spawn_enchanting", enchanting);
    // A baby's dimensions (`getDefaultDimensions` while a baby).
    var babies = new JsonObject();
    var defaultDimensions = LivingEntity.class.getDeclaredMethod("getDefaultDimensions", Pose.class);
    defaultDimensions.setAccessible(true);
    for (var type : java.util.stream.Stream.of(FAMILY, NETHER, List.of("minecraft:drowned")).flatMap(List::stream).toList()) {
      var m = MobAiOracle.mob(type, level);
      m.setBaby(true);
      var d = (net.minecraft.world.entity.EntityDimensions)defaultDimensions.invoke(m, Pose.STANDING);
      var row = new JsonArray(); row.add(Float.floatToRawIntBits(d.width())); row.add(Float.floatToRawIntBits(d.height()));
      row.add(Float.floatToRawIntBits(d.eyeHeight())); babies.add(type, row);
    }
    out.add("babies", babies);
    // The slot each equippable item goes to and the types that may wear it
    // (null: any), as a mob picking up loot reads them.
    var equippable = new JsonObject();
    BuiltInRegistries.ITEM.keySet().stream().sorted(Comparator.comparing(Identifier::toString)).forEach(id -> {
      var e = BuiltInRegistries.ITEM.getValue(id).components().get(net.minecraft.core.component.DataComponents.EQUIPPABLE);
      if (e == null) return;
      var row = new JsonArray(); row.add(e.slot().getName());
      if (e.allowedEntities().isEmpty()) row.add(JsonNull.INSTANCE);
      else { var t = new JsonArray(); e.allowedEntities().get().forEach(h -> t.add(id(h))); row.add(t); }
      row.add(e.equipSound().orElseThrow().value().location().toString());
      // Whether a hand puts it on a mob, and the sound of shears taking it off.
      row.add(e.equipOnInteract());
      row.add(e.canBeSheared() ? new JsonPrimitive(e.shearingSound().orElseThrow().value().location().toString()) : JsonNull.INSTANCE);
      equippable.add(id.toString(), row);
    });
    out.add("equippable", equippable);
    // The attribute modifiers each effect gives at amplifiers 0 to 3
    // (`MobEffect.createModifiers`): attribute, id, operation and amounts.
    var effectModifiers = new JsonObject();
    for (var effect : BuiltInRegistries.MOB_EFFECT) {
      var rows = new LinkedHashMap<String, JsonArray>();
      for (int amplifier = 0; amplifier <= 3; amplifier++) {
        final int a = amplifier;
        effect.createModifiers(a, (attribute, modifier) -> {
          var key = id(attribute) + "|" + modifier.id();
          var row = rows.computeIfAbsent(key, k -> {
            var r = new JsonArray(); r.add(id(attribute)); r.add(modifier.id().toString()); r.add(modifier.operation().getSerializedName());
            r.add(new JsonArray()); return r;
          });
          row.get(3).getAsJsonArray().add(bits(modifier.amount()));
        });
      }
      if (!rows.isEmpty()) {
        var list = new JsonArray(); rows.values().forEach(list::add);
        effectModifiers.add(BuiltInRegistries.MOB_EFFECT.getKey(effect).toString(), list);
      }
    }
    out.add("effect_modifiers", effectModifiers);
    // The ids of the sounds the hostiles play beyond the AI and combat facts'.
    var soundNames = new TreeSet<String>(List.of("minecraft:entity.creeper.primed",
        "minecraft:item.flintandsteel.use", "minecraft:item.firecharge.use"));
    for (var row : equippable.entrySet()) soundNames.add(row.getValue().getAsJsonArray().get(2).getAsString());
    var sounds = new JsonObject();
    for (var n : soundNames) sounds.addProperty(n, BuiltInRegistries.SOUND_EVENT.getId(BuiltInRegistries.SOUND_EVENT.getValue(Identifier.parse(n))));
    out.add("sounds", sounds);
    // The types water and rain hurt (`isSensitiveToWater`).
    var sensitive = new TreeSet<String>();
    for (var type : BuiltInRegistries.ENTITY_TYPE) {
      try {
        if (type.create(level, net.minecraft.world.entity.EntitySpawnReason.COMMAND)
            instanceof net.minecraft.world.entity.LivingEntity living && living.isSensitiveToWater())
          sensitive.add(BuiltInRegistries.ENTITY_TYPE.getKey(type).toString());
      } catch (Throwable ignored) {}
    }
    var sensitiveList = new JsonArray(); sensitive.forEach(sensitiveList::add);
    out.add("water_sensitive", sensitiveList);
    // The effects each living type refuses (`canBeAffected`: its type tags and
    // the spiders', withers', nautiluses' and parched's own rules), by type.
    var immunities = new JsonObject();
    var refusing = new TreeMap<String, JsonArray>();
    for (var type : BuiltInRegistries.ENTITY_TYPE) {
      net.minecraft.world.entity.Entity entity;
      try { entity = type.create(level, net.minecraft.world.entity.EntitySpawnReason.COMMAND); } catch (Throwable ignored) { continue; }
      if (!(entity instanceof net.minecraft.world.entity.LivingEntity living)) continue;
      var refused = new JsonArray();
      for (var effect : BuiltInRegistries.MOB_EFFECT)
        if (!living.canBeAffected(new net.minecraft.world.effect.MobEffectInstance(BuiltInRegistries.MOB_EFFECT.wrapAsHolder(effect), 1)))
          refused.add(BuiltInRegistries.MOB_EFFECT.getKey(effect).toString());
      if (!refused.isEmpty()) refusing.put(BuiltInRegistries.ENTITY_TYPE.getKey(type).toString(), refused);
    }
    refusing.forEach(immunities::add);
    out.add("effect_immunities", immunities);
    // `VillagerType.byBiome`: the biomes whose villagers are not plains'.
    var byBiome = (Map<?, ?>)MobAiOracle.field(net.minecraft.world.entity.npc.villager.VillagerType.class, "BY_BIOME").get(null);
    var types = new TreeMap<String, String>();
    for (var e : byBiome.entrySet())
      types.put(((ResourceKey<?>)e.getKey()).identifier().toString(), ((ResourceKey<?>)e.getValue()).identifier().toString());
    var villagerTypes = new JsonObject(); types.forEach(villagerTypes::addProperty);
    out.add("villager_types", villagerTypes);
    out.addProperty("default_villager_type", net.minecraft.world.entity.npc.villager.VillagerData.DEFAULT_TYPE.identifier().toString());
    // The villager types in registry order (their network ids).
    var villagerTypeIds = new JsonArray();
    for (var t : BuiltInRegistries.VILLAGER_TYPE) villagerTypeIds.add(BuiltInRegistries.VILLAGER_TYPE.getKey(t).toString());
    out.add("villager_type_ids", villagerTypeIds);
    // The professions in registry order (`Registry.getRandom` draws an index; their network ids).
    var professions = new JsonArray();
    for (var p : BuiltInRegistries.VILLAGER_PROFESSION) professions.add(BuiltInRegistries.VILLAGER_PROFESSION.getKey(p).toString());
    out.add("professions", professions);
    return out;
  }

  // ---- spawns ----

  record Setting(Difficulty difficulty, long time, long inhabited, float moon) {}

  static JsonObject equipment(Mob m) {
    var out = new JsonObject();
    for (var slot : EquipmentSlot.VALUES) {
      var stack = m.getItemBySlot(slot);
      if (stack.isEmpty()) continue;
      var row = new JsonObject();
      row.addProperty("item", BuiltInRegistries.ITEM.getKey(stack.getItem()).toString());
      var enchantments = new JsonArray();
      for (var e : stack.getEnchantments().entrySet()) {
        var pair = new JsonArray(); pair.add(id(e.getKey())); pair.add(e.getIntValue()); enchantments.add(pair);
      }
      row.add("enchantments", enchantments);
      out.add(slot.getName(), row);
    }
    return out;
  }

  static JsonObject attributes(Mob m) {
    var out = new JsonObject();
    for (var name : ATTRIBUTES) {
      Holder<Attribute> holder = BuiltInRegistries.ATTRIBUTE.get(Identifier.parse(name)).orElseThrow();
      var instance = m.getAttribute(holder);
      if (instance == null) continue;
      var row = new JsonObject(); row.addProperty("base", bits(instance.getBaseValue()));
      var modifiers = new JsonArray();
      instance.getModifiers().stream().sorted(Comparator.comparing(a -> a.id().toString())).forEach(a -> {
        var mod = new JsonArray(); mod.add(a.id().toString()); mod.add(bits(a.amount())); mod.add(a.operation().getSerializedName());
        modifiers.add(mod);
      });
      row.add("modifiers", modifiers);
      out.add(name, row);
    }
    return out;
  }

  /** A mob its spawn made or that made others, with all that ride it. */
  static JsonObject stack(Mob m) throws Exception {
    var out = new JsonObject();
    out.addProperty("type", BuiltInRegistries.ENTITY_TYPE.getKey(m.getType()).toString());
    out.addProperty("baby", m.isBaby());
    out.addProperty("left_handed", m.isLeftHanded());
    out.addProperty("persistent", m.isPersistenceRequired());
    out.addProperty("yaw", Float.floatToRawIntBits(m.getYRot()));
    out.add("equipment", equipment(m));
    var saddle = m.getDropChances().byEquipment(EquipmentSlot.SADDLE);
    out.addProperty("saddle_drops", saddle > 1);
    if (m instanceof net.minecraft.world.entity.animal.nautilus.ZombieNautilus n)
      out.addProperty("variant", n.getVariant().unwrapKey().orElseThrow().identifier().toString());
    if (m instanceof net.minecraft.world.entity.animal.chicken.Chicken c) out.addProperty("jockey", c.isChickenJockey());
    var riders = new JsonArray();
    for (var p : m.getPassengers()) riders.add(stack((Mob)p));
    out.add("riders", riders);
    return out;
  }

  static JsonObject spawn(Level level, String type, Setting s, EntitySpawnReason reason, boolean chicken, int roof, String biome,
      long levelSeed, long mobSeed, HolderLookup.Provider lookup) throws Exception {
    return spawn(level, type, s, reason, chicken, roof, biome, levelSeed, mobSeed, lookup, List.of());
  }

  /** `before`: the randoms' seeds of those of its pack that spawn before it (VMC-097d). */
  static JsonObject spawn(Level level, String type, Setting s, EntitySpawnReason reason, boolean chicken, int roof, String biome,
      long levelSeed, long mobSeed, HolderLookup.Provider lookup, List<Long> before) throws Exception {
    level.entities.clear(); level.blocks.clear();
    level.spawned = new ArrayList<>();
    level.difficulty = s.difficulty;
    level.local = new DifficultyInstance(s.difficulty, s.time, s.inhabited, s.moon);
    level.biome = lookup.lookupOrThrow(Registries.BIOME).getOrThrow(ResourceKey.create(Registries.BIOME, Identifier.parse(biome)));
    // A floor, and a roof a camel husk would not fit under (a husk's natural
    // spawn tries for one only where it fits).
    for (int y : new int[]{63, roof})
      for (var b : MobAiOracle.floor(y, 6, Blocks.STONE.defaultBlockState())) level.blocks.put(new BlockPos(b.x(), b.y(), b.z()), b.state());
    var random = (net.minecraft.util.RandomSource)MobAiOracle.field(net.minecraft.world.level.Level.class, "random").get(level);
    random.setSeed(levelSeed);
    SpawnGroupData pack = null;
    for (long seed : before) {
      var other = MobAiOracle.mob(type, level);
      other.getRandom().setSeed(seed);
      other.snapTo(0.5, 64, 0.5, 0, 0);
      pack = other.finalizeSpawn(level, level.local, reason, pack);
      level.entities.clear(); level.spawned.clear();
    }
    var m = MobAiOracle.mob(type, level);
    m.getRandom().setSeed(mobSeed);
    // A zombie villager's profession is drawn as it is made (`defineSynchedData`), from its random.
    if (m instanceof net.minecraft.world.entity.monster.zombie.ZombieVillager zv) {
      var init = zv.getClass().getDeclaredMethod("initializeZombieVillagerData", net.minecraft.util.RandomSource.class);
      init.setAccessible(true);
      var data = (net.minecraft.world.entity.npc.villager.VillagerData)init.invoke(null, zv.getRandom());
      var accessor = (net.minecraft.network.syncher.EntityDataAccessor<net.minecraft.world.entity.npc.villager.VillagerData>)
          MobAiOracle.field(zv.getClass(), "DATA_VILLAGER_DATA").get(null);
      zv.getEntityData().set(accessor, data);
    }
    m.snapTo(0.5, 64, 0.5, 0, 0);
    level.entities.add(m);
    if (chicken) {
      var c = new net.minecraft.world.entity.animal.chicken.Chicken(EntityTypes.CHICKEN, level);
      c.snapTo(2.5, 64, 1.5, 0, 0);
      level.entities.add(c);
    }
    m.finalizeSpawn(level, level.local, reason, pack);
    var out = new JsonObject();
    if (!before.isEmpty()) {
      var seeds = new JsonArray(); before.forEach(seeds::add); out.add("before", seeds);
      var effects = new JsonArray();
      m.getActiveEffects().forEach(e -> effects.add(e.getEffect().getRegisteredName() + " " + e.getDuration()));
      out.add("effects", effects);
      if (m instanceof net.minecraft.world.entity.animal.rabbit.Rabbit r) out.addProperty("rabbit", r.getVariant().id());
    }
    out.addProperty("type", type); out.addProperty("difficulty", s.difficulty.getSerializedName());
    out.addProperty("time", s.time); out.addProperty("inhabited", s.inhabited); out.addProperty("moon", Float.floatToRawIntBits(s.moon));
    out.addProperty("reason", reason.name().toLowerCase()); out.addProperty("chicken", chicken); out.addProperty("roof", roof); out.addProperty("biome", biome);
    out.addProperty("level_seed", levelSeed); out.addProperty("mob_seed", mobSeed);
    out.addProperty("halloween", net.minecraft.util.SpecialDates.isHalloween());
    out.add("equipment", equipment(m));
    var chances = new JsonObject();
    for (var slot : EquipmentSlot.VALUES) {
      float c = m.getDropChances().byEquipment(slot);
      if (c != DropChances.DEFAULT_EQUIPMENT_DROP_CHANCE) chances.addProperty(slot.getName(), Float.floatToRawIntBits(c));
    }
    out.add("drop_chances", chances);
    out.addProperty("left_handed", m.isLeftHanded());
    out.addProperty("can_pick_up_loot", m.canPickUpLoot());
    out.addProperty("baby", m.isBaby());
    if (m instanceof net.minecraft.world.entity.monster.zombie.Zombie z) out.addProperty("can_break_doors", z.canBreakDoors());
    // A piglin's first hunt waits (`PiglinAi.initMemories`).
    if (m instanceof net.minecraft.world.entity.monster.piglin.Piglin p)
      out.addProperty("hunted_recently", p.getBrain().getTimeUntilExpiry(net.minecraft.world.entity.ai.memory.MemoryModuleType.HUNTED_RECENTLY));
    out.add("attributes", attributes(m));
    out.addProperty("health", Float.floatToRawIntBits(m.getHealth()));
    if (m instanceof net.minecraft.world.entity.monster.zombie.ZombieVillager zv) {
      var d = zv.getVillagerData();
      var v = new JsonArray(); v.add(id(d.type())); v.add(id(d.profession())); v.add(d.level());
      out.add("villager", v);
    }
    // The vehicle it rides: a chicken that was there, or one it made.
    var vehicle = m.getVehicle();
    out.addProperty("jockey", vehicle == null ? null : level.spawned.contains(vehicle) ? "new" : "existing");
    out.add("stack", stack((Mob)m.getRootVehicle()));
    out.addProperty("level_seed_after", seed(random));
    out.addProperty("mob_seed_after", seed(m.getRandom()));
    // Then a death (`dropCustomDeathLoot`): by a player with or without a
    // Looting sword, or by no player; what equipment drops, worn.
    var killer = new MobAiOracle.Fighter(level, 1, net.minecraft.world.level.GameType.SURVIVAL);
    int looting = (int)(Math.abs(levelSeed) % 3);
    var sword = new ItemStack(net.minecraft.world.item.Items.IRON_SWORD);
    if (looting > 0) sword.enchant(lookup.lookupOrThrow(Registries.ENCHANTMENT).getOrThrow(net.minecraft.world.item.enchantment.Enchantments.LOOTING), looting);
    killer.setItemSlot(EquipmentSlot.MAINHAND, sword);
    boolean byPlayer = Math.abs(mobSeed) % 4 != 0;
    level.spawned.clear();
    var drop = Mob.class.getDeclaredMethod("dropCustomDeathLoot", net.minecraft.server.level.ServerLevel.class, net.minecraft.world.damagesource.DamageSource.class, boolean.class);
    drop.setAccessible(true);
    drop.invoke(m, level, level.damageSources().playerAttack(killer), byPlayer);
    var drops = new JsonArray();
    for (var e : level.spawned) if (e instanceof net.minecraft.world.entity.item.ItemEntity item) {
      var row = new JsonArray(); row.add(BuiltInRegistries.ITEM.getKey(item.getItem().getItem()).toString()); row.add(item.getItem().getDamageValue()); drops.add(row);
    }
    var death = new JsonObject(); death.addProperty("looting", looting); death.addProperty("by_player", byPlayer);
    death.add("drops", drops); death.addProperty("mob_seed_after", seed(m.getRandom()));
    out.add("death", death);
    return out;
  }

  static JsonObject spawns(Level level, HolderLookup.Provider lookup) throws Exception {
    // Local difficulty from a fresh world, a middling one and a full one (special multiplier 1).
    var settings = new ArrayList<Setting>();
    for (var d : List.of(Difficulty.EASY, Difficulty.NORMAL, Difficulty.HARD)) {
      settings.add(new Setting(d, 0L, 0L, 0.0F));
      settings.add(new Setting(d, 900_000L, 1_200_000L, 0.5F));
      settings.add(new Setting(d, 3_000_000L, 4_000_000L, 1.0F));
    }
    var biomes = List.of("minecraft:plains", "minecraft:desert", "minecraft:snowy_plains", "minecraft:swamp");
    var cases = new JsonArray();
    var picker = new Random(43L);
    for (var type : java.util.stream.Stream.of(FAMILY, NETHER, SKELETONS, CREEPERS_SPIDERS, CUBES, OTHERS, ILLAGERS).flatMap(List::stream).toList())
      for (var s : settings)
        for (int i = 0; i < 120; i++) {
          var reason = i % 10 == 9 ? EntitySpawnReason.SPAWNER
              : i % 10 == 8 && (NETHER.contains(type) || ILLAGERS.contains(type)) ? EntitySpawnReason.STRUCTURE
              : i % 10 == 7 && ILLAGERS.contains(type) ? EntitySpawnReason.PATROL : EntitySpawnReason.NATURAL;
          // Every third under a high roof, where a camel husk fits.
          cases.add(spawn(level, type, s, reason, i % 2 == 0, i % 3 == 0 ? 70 : 66, biomes.get(picker.nextInt(biomes.size())),
              picker.nextLong(), picker.nextLong(), lookup));
        }
    // The second to fourth of a pack (VMC-097d): babies among them, one kind
    // of rabbit, one effect for spiders on hard.
    for (var type : List.of("zombie", "husk", "drowned", "zombified_piglin", "spider", "hoglin", "strider", "cow", "mooshroom", "pig", "sheep",
        "chicken", "rabbit", "goat", "frog", "armadillo"))
      for (int i = 0; i < 216; i++) {
        var before = new ArrayList<Long>();
        for (int n = 0; n <= i % 3; n++) before.add(picker.nextLong());
        var s = settings.get(type.equals("spider") ? 8 : i % settings.size());
        cases.add(spawn(level, "minecraft:" + type, s, i % 4 == 0 ? EntitySpawnReason.CHUNK_GENERATION : EntitySpawnReason.NATURAL, false, 66,
            biomes.get(picker.nextInt(biomes.size())), picker.nextLong(), picker.nextLong(), lookup, before));
      }
    // More of those that come in pairs, where they do.
    for (var type : List.of("minecraft:strider", "minecraft:spider", "minecraft:husk", "minecraft:drowned"))
      for (int i = 0; i < 1500; i++) {
        var reason = type.equals("minecraft:drowned") && i % 2 == 0 ? EntitySpawnReason.STRUCTURE : EntitySpawnReason.NATURAL;
        var biome = i % 5 == 0 ? "minecraft:river" : i % 5 == 1 ? "minecraft:warm_ocean" : "minecraft:ocean";
        cases.add(spawn(level, type, settings.get(i % settings.size()), reason, false, 70, biome,
            picker.nextLong(), picker.nextLong(), lookup));
      }
    var out = new JsonObject(); out.addProperty("version", Pin.VERSION); out.add("cases", cases);
    return out;
  }

  public static void main(String[] args) throws Exception {
    if (args[0].equals("cases")) {
      var level = MobAiOracle.setup(Day.class);
      var out = cases(level);
      Files.writeString(Path.of(args[1]), new GsonBuilder().disableHtmlEscaping().serializeNulls().create().toJson(out));
      System.out.println("PASS: " + out.getAsJsonArray("cases").size() + " vanilla hostile traces (zombies: baby, daylight, husk, fire, villager, pickup, drowning; skeletons: bow, melee, sun, stray, bogged, freezing; creepers, spiders).");
      return;
    }
    SharedConstants.tryDetectVersion(); Bootstrap.bootStrap();
    MobAiOracle.unsafe = (sun.misc.Unsafe)MobAiOracle.field(sun.misc.Unsafe.class, "theUnsafe").get(null);
    try (var resources = new MultiPackResourceManager(PackType.SERVER_DATA, List.of(ServerPacksSource.createVanillaPackSource().fullResources()))) {
      // The registries with their tags, as `WorldLoader` loads them (as `LootOracle` does).
      var layered = RegistryLayer.createRegistryAccess();
      var pending = net.minecraft.tags.TagLoader.loadTagsForExistingRegistries(resources, layered.getLayer(RegistryLayer.STATIC));
      var context = net.minecraft.tags.TagLoader.buildUpdatedLookups(layered.getAccessForLoading(RegistryLayer.WORLD), pending);
      var world = net.minecraft.resources.RegistryDataLoader.load(resources, context,
          net.minecraft.resources.RegistryDataLoader.WORLD_REGISTRIES, Runnable::run).join();
      pending.forEach(Registry.PendingTags::apply);
      var lookup = HolderLookup.Provider.create(Stream.concat(context.stream(), world.listRegistries()));
      BuiltInRegistries.DATA_COMPONENT_INITIALIZERS.build(lookup).forEach(p -> p.apply());
      var access = new RegistryAccess.ImmutableRegistryAccess(Stream.concat(
          Stream.of(BuiltInRegistries.REGISTRY).flatMap(r -> r.stream().map(x -> (Registry<?>)x)),
          world.registries().map(e -> e.value())).toList()).freeze();
      var level = MobAiOracle.probe(Level.class, lookup, access, null);
      level.sources = new DamageSources(access);
      var json = new GsonBuilder().disableHtmlEscaping().serializeNulls();
      switch (args[0]) {
        case "facts" -> {
          Files.writeString(Path.of(args[1]), json.setPrettyPrinting().create().toJson(facts(level, lookup, resources)) + "\n");
          System.out.println("PASS: hostile facts written");
        }
        case "spawns" -> {
          var out = spawns(level, lookup);
          Files.writeString(Path.of(args[1]), json.create().toJson(out));
          System.out.println("PASS: " + out.getAsJsonArray("cases").size() + " vanilla finalizeSpawn results (zombie family, piglins, brutes, zoglins, skeletons, magma cubes, hoglins, wither skeletons).");
        }
        case "effects" -> {
          var out = effects(level);
          Files.writeString(Path.of(args[1]), json.create().toJson(out));
          System.out.println("PASS: " + out.size() + " vanilla effect scripts on fresh mobs (refusals, modifiers through refresh, promotion and expiry, Health Boost and Absorption clamps, undead instant effects).");
        }
        case "removal" -> {
          var out = removal(level);
          Files.writeString(Path.of(args[1]), json.create().toJson(out));
          System.out.println("PASS: vanilla Weaving, Wind Charged and Infested draws over " + out.getAsJsonArray("weaving").size() + " seeds.");
        }
        default -> throw new IllegalArgumentException("usage: HostileOracle facts|spawns|cases|effects|removal OUT.json");
      }
    }
  }
}
