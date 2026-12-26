import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.resources.Identifier;
import net.minecraft.world.InteractionHand;
import net.minecraft.world.InteractionResult;
import net.minecraft.world.damagesource.DamageSource;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.ai.attributes.Attributes;
import net.minecraft.world.entity.animal.wolf.Wolf;
import net.minecraft.world.entity.monster.cubemob.SulfurCube;
import net.minecraft.world.item.ItemStack;
import net.minecraft.world.level.GameType;
import net.minecraft.world.phys.Vec3;

/**
 * One tame animal at a time (wolves of VMC-043g, the pets of VMC-043h),
 * beside `AnimalOracle`'s ticking ones: `hands`, a player's use of an item
 * (or nothing) on animals of every state (wild, its own, another's; sitting,
 * hurt, armoured, a baby); `hits`, damage of several kinds on them, wolves
 * with and without armour; `packs`, eight wolves finishing their spawn as one
 * group in a biome, and as many foxes, pandas, polar bears (VMC-043i) and sulfur
 * cubes (VMC-043m6). Each with what it left of the animal, its sounds and
 * events, and its random.
 */
public class TameOracle {
  static final Map<String, List<String>> ITEMS = new TreeMap<>(Map.of(
      "minecraft:wolf", List.of("minecraft:air", "minecraft:bone", "minecraft:beef", "minecraft:rotten_flesh",
          "minecraft:rabbit_stew", "minecraft:cod", "minecraft:red_dye", "minecraft:blue_dye", "minecraft:wolf_armor",
          "minecraft:armadillo_scute", "minecraft:shears", "minecraft:stick"),
      "minecraft:cat", List.of("minecraft:air", "minecraft:cod", "minecraft:salmon", "minecraft:cooked_cod", "minecraft:red_dye",
          "minecraft:blue_dye", "minecraft:stick"),
      "minecraft:ocelot", List.of("minecraft:air", "minecraft:cod", "minecraft:salmon", "minecraft:stick"),
      "minecraft:parrot", List.of("minecraft:air", "minecraft:wheat_seeds", "minecraft:torchflower_seeds", "minecraft:cookie",
          "minecraft:pitcher_pod", "minecraft:stick"),
      // VMC-043i: no one tames them, but they take food.
      "minecraft:fox", List.of("minecraft:air", "minecraft:sweet_berries", "minecraft:glow_berries", "minecraft:chicken", "minecraft:stick"),
      "minecraft:panda", List.of("minecraft:bamboo", "minecraft:air", "minecraft:bamboo", "minecraft:stick"),
      "minecraft:polar_bear", List.of("minecraft:air", "minecraft:cod", "minecraft:stick"),
      "minecraft:sulfur_cube", List.of("minecraft:air", "minecraft:slime_ball", "minecraft:golden_dandelion", "minecraft:shears", "minecraft:flint_and_steel",
          "minecraft:fire_charge", "minecraft:oak_planks", "minecraft:tnt", "minecraft:stick")));
  // A sulfur cube (VMC-043m6), no animal: its state is `cube` and `data`.
  static final String CUBE = "minecraft:sulfur_cube";
  static final Set<String> WILD = Set.of("minecraft:fox", "minecraft:panda", "minecraft:polar_bear");
  static java.lang.reflect.Field seedField;

  static JsonArray heard(AnimalOracle.Farm level, Mob m) {
    var out = new JsonArray();
    level.sounds.getOrDefault(m, List.of()).forEach(out::add);
    return out;
  }

  static JsonArray hex(Vec3 v) {
    var a = new JsonArray();
    for (double d : new double[] {v.x, v.y, v.z}) a.add(String.format("%016x", Double.doubleToRawLongBits(d)));
    return a;
  }

  static long level(AnimalOracle.Farm level, long seed) throws Exception {
    MobAiOracle.unsafe.putObject(level, MobAiOracle.unsafe.objectFieldOffset(net.minecraft.world.level.Level.class.getDeclaredField("random")),
        net.minecraft.util.RandomSource.create(seed));
    return after(level);
  }

  static long after(AnimalOracle.Farm level) throws Exception {
    return ((java.util.concurrent.atomic.AtomicLong)seedField.get(level.getRandom())).get();
  }

  static Mob animal(AnimalOracle.Farm level, String type, List<? extends LivingEntity> players, Map<String, Object> data, int age, long seed) throws Exception {
    var m = MobAiOracle.mob(type, level);
    var at = new Vec3(.5, 64, .5);
    if (m instanceof SulfurCube c) cube(c, data);
    else AnimalOracle.setup(m, new AnimalOracle.Beast(type, at, 0, seed, age, data), players);
    // What it wears counts.
    var changed = LivingEntity.class.getDeclaredMethod("detectEquipmentUpdates"); changed.setAccessible(true); changed.invoke(m);
    m.snapTo(at.x, at.y, at.z, 0, 0);
    m.setSilent(false);
    // Ticked before: what it puts on is heard.
    MobAiOracle.field(Entity.class, "firstTick").setBoolean(m, false);
    m.getRandom().setSeed(seed);
    level.entities.add(m);
    return m;
  }

  /** One of a size with a block, which acts on it, its fuse and its age. */
  static void cube(SulfurCube c, Map<String, Object> data) throws Exception {
    if (data.isEmpty()) return;
    c.setSize((Integer)data.get("size"), true);
    if (data.get("block") instanceof String block) {
      c.setItemSlot(EquipmentSlot.BODY, new ItemStack(BuiltInRegistries.ITEM.getValue(Identifier.parse(block))));
      var changed = LivingEntity.class.getDeclaredMethod("detectEquipmentUpdates"); changed.setAccessible(true); changed.invoke(c);
    }
    c.setAge((Integer)data.get("age"));
    var lock = AgeableMob.class.getDeclaredMethod("setAgeLocked", boolean.class); lock.setAccessible(true); lock.invoke(c, data.get("age_locked"));
    if (data.get("fuse") instanceof Integer fuse) MobAiOracle.field(SulfurCube.class, "fuse").setInt(c, fuse);
    if (data.get("health") instanceof Float health) c.setHealth(health);
  }

  static JsonObject data(Mob m) throws Exception {
    if (!(m instanceof SulfurCube c)) return AnimalOracle.data(m);
    var o = new JsonObject(); var block = c.getItemBySlot(EquipmentSlot.BODY);
    o.addProperty("size", c.getSize()); o.addProperty("age", c.getAge()); o.addProperty("age_locked", c.isAgeLocked());
    o.addProperty("fuse", MobAiOracle.field(SulfurCube.class, "fuse").getInt(c)); o.addProperty("pickup_timer", MobAiOracle.field(SulfurCube.class, "pickupTimer").getInt(c));
    o.addProperty("block", block.isEmpty() ? null : BuiltInRegistries.ITEM.getKey(block.getItem()).toString());
    return o;
  }

  static void clear(AnimalOracle.Farm level) {
    level.entities.clear(); level.sounds.clear(); level.ids = 0; level.time = 1000L;
    level.edits = new ArrayList<>(); level.added = new ArrayList<>();
  }

  static JsonObject state(Mob m) throws Exception {
    var o = new JsonObject(); o.add("data", data(m)); o.addProperty("health", m.getHealth());
    o.addProperty("maximum", m.getAttributeBaseValue(Attributes.MAX_HEALTH));
    o.addProperty("seed", AnimalOracle.seedOf(seedField, m));
    return o;
  }

  /** The state of one of `type` for a row: whose it is, and what else sets it apart. */
  static Map<String, Object> drawn(String type, Random pick) {
    var d = new HashMap<String, Object>();
    if (type.equals(CUBE)) {
      boolean small = pick.nextInt(4) == 0;
      d.put("size", small ? 1 : 2); d.put("age", small ? -1 - pick.nextInt(24000) : pick.nextInt(3) * 100); d.put("age_locked", pick.nextInt(4) == 0);
      if (!small && pick.nextInt(4) > 0) {
        d.put("block", List.of("minecraft:oak_planks", "minecraft:tnt", "minecraft:tnt", "minecraft:iron_block").get(pick.nextInt(4)));
        if (d.get("block").equals("minecraft:tnt") && pick.nextInt(4) == 0) d.put("fuse", 60);
      }
      if (pick.nextInt(3) == 0) d.put("health", 1.0F + pick.nextInt(3));
      return d;
    }
    int whose = pick.nextInt(6);
    if (WILD.contains(type)) {
      if (type.equals("minecraft:fox")) {
        if (whose < 2) d.put("trusted", whose);
        if (pick.nextInt(3) == 0) d.put("fox", "snow");
        if (pick.nextInt(3) == 0) d.put("holds", "minecraft:egg");
      }
      if (type.equals("minecraft:panda")) {
        var genes = List.of("normal", "lazy", "worried", "playful", "brown", "weak", "aggressive");
        d.put("genes", genes.get(pick.nextInt(7)) + "," + genes.get(pick.nextInt(7)));
        if (whose == 0) d.put("on_back", true);
        if (whose == 1) d.put("sit", true);
        if (pick.nextInt(3) == 0) d.put("holds", "minecraft:bamboo");
      }
      if (pick.nextInt(3) == 0) d.put("in_love", 300);
      if (pick.nextInt(3) == 0) d.put("health", 1.0F + pick.nextInt(9));
      return d;
    }
    boolean parrot = type.equals("minecraft:parrot");
    if (parrot) d.put("parrot", pick.nextInt(5));
    if (type.equals("minecraft:ocelot")) {
      if (whose < 3) d.put("trusting", true);
      if (pick.nextBoolean()) d.put("health", 1.0F + pick.nextInt(9));
    } else if (whose < (parrot ? 4 : 5)) {
      d.put("owner", whose == (parrot ? 3 : 4) ? 1 : 0);
      if (!parrot) d.put("collar", pick.nextInt(3) == 0 ? 11 : 14);
      if (pick.nextBoolean()) d.put("ordered", true);
      boolean wolf = type.equals("minecraft:wolf");
      if (wolf && pick.nextBoolean()) d.put("armor", pick.nextInt(60));
      if (pick.nextBoolean()) d.put("health", 1.0F + pick.nextInt(wolf ? 39 : parrot ? 5 : 9));
    }
    return d;
  }

  /** Now and then a baby's, but no parrot's. */
  static int age(String type, Random pick) {
    return pick.nextInt(6) == 0 && !type.equals("minecraft:parrot") ? -12000 : 0;
  }

  static JsonArray hands(AnimalOracle.Farm level, String type, int rows) throws Exception {
    var out = new JsonArray();
    var pick = new Random(91L);
    var items = ITEMS.get(type);
    for (int n = 0; n < rows; n++) {
      clear(level); level(level, n);
      // As the server's own players, whom animals fall in love for.
      var players = new ArrayList<MobAiOracle.ServerFighter>();
      var mode = pick.nextInt(3) == 0 ? "creative" : "survival";
      for (int i = 1; i <= 2; i++) {
        var made = new MobAiOracle.Fighter(level, i, GameType.byName(i == 1 ? mode : "survival"));
        made.getAbilities().instabuild = i == 1 && mode.equals("creative");
        var player = MobAiOracle.serverFighter(made);
        // Advancements that wait for nothing.
        var advancements = (net.minecraft.server.PlayerAdvancements)MobAiOracle.unsafe.allocateInstance(net.minecraft.server.PlayerAdvancements.class);
        MobAiOracle.setFinal(net.minecraft.server.PlayerAdvancements.class, "activeTriggers", advancements, new IdentityHashMap<>());
        MobAiOracle.setFinal(net.minecraft.server.level.ServerPlayer.class, "advancements", player, advancements);
        var stats = (net.minecraft.stats.ServerStatsCounter)MobAiOracle.unsafe.allocateInstance(net.minecraft.stats.ServerStatsCounter.class);
        MobAiOracle.setFinal(net.minecraft.stats.StatsCounter.class, "stats", stats, new it.unimi.dsi.fastutil.objects.Object2IntOpenHashMap<>());
        MobAiOracle.setFinal(net.minecraft.stats.ServerStatsCounter.class, "dirty", stats, new HashSet<>());
        MobAiOracle.setFinal(net.minecraft.server.level.ServerPlayer.class, "stats", player, stats);
        players.add(player);
      }
      var f = players.get(0);
      f.snapTo(1.5, 64, 1.5, 0, 0);
      boolean sneaking = pick.nextInt(5) == 0;
      f.setShiftKeyDown(sneaking);
      var item = items.get(n % items.size());
      var stack = item.equals("minecraft:air") ? ItemStack.EMPTY
          : new ItemStack(BuiltInRegistries.ITEM.getValue(Identifier.parse(item)), 1);
      if (stack.isStackable()) stack.setCount(1 + pick.nextInt(3));
      if (item.equals("minecraft:wolf_armor")) stack.setDamageValue(pick.nextInt(40));
      f.setItemInHand(InteractionHand.MAIN_HAND, stack);
      var m = animal(level, type, players, drawn(type, pick), age(type, pick), pick.nextLong());
      level.entities.addAll(players);
      var o = new JsonObject(); o.addProperty("type", type); o.add("before", state(m)); o.addProperty("mode", mode); o.addProperty("sneaking", sneaking);
      o.addProperty("item", item); o.addProperty("count", stack.getCount()); o.addProperty("damage", stack.getDamageValue());
      var result = f.interactOn(m, InteractionHand.MAIN_HAND, Vec3.ZERO);
      o.addProperty("taken", result.consumesAction());
      o.addProperty("swing", result instanceof InteractionResult.Success s && s.swingSource() == InteractionResult.SwingSource.SERVER_ONLY);
      var left = f.getItemInHand(InteractionHand.MAIN_HAND);
      o.addProperty("left", BuiltInRegistries.ITEM.getKey(left.getItem()).toString()); o.addProperty("left_count", left.getCount());
      o.addProperty("left_damage", left.getDamageValue());
      o.add("after", state(m)); o.add("sounds", heard(level, m));
      var drops = new JsonArray();
      for (var e : level.added) if (e instanceof net.minecraft.world.entity.item.ItemEntity i) {
        var drop = new JsonObject(); drop.addProperty("item", BuiltInRegistries.ITEM.getKey(i.getItem().getItem()).toString());
        drop.addProperty("damage", i.getItem().getDamageValue()); drop.add("position", MobAiOracle.bits(i.position())); drops.add(drop);
      }
      o.add("drops", drops);
      out.add(o);
    }
    return out;
  }

  static JsonArray hits(AnimalOracle.Farm level, String type, int rows) throws Exception {
    var out = new JsonArray();
    var pick = new Random(92L);
    var kinds = List.of("generic", "fall", "drown", "magic", "in_fire", "cactus", "player_attack");
    for (int n = 0; n < rows; n++) {
      clear(level); level(level, n);
      var f = new MobAiOracle.Fighter(level, 1, GameType.SURVIVAL);
      f.snapTo(3.5, 64, 2.5, 0, 0);
      // A cube with a block flies by where its hitter stands and looks.
      if (type.equals(CUBE)) f.snapTo(pick.nextInt(25) / 8.0 - 1, 63 + pick.nextInt(17) / 8.0, pick.nextInt(25) / 8.0 - 1, pick.nextInt(360) - 180, pick.nextInt(121) - 60);
      var d = new HashMap<String, Object>();
      if (WILD.contains(type) || type.equals(CUBE)) d = new HashMap<>(drawn(type, pick));
      else if (type.equals("minecraft:ocelot")) {
        if (pick.nextBoolean()) d.put("trusting", true);
      } else if (pick.nextInt(5) > 0) {
        d.put("owner", 0);
        if (type.equals("minecraft:wolf") && pick.nextInt(3) > 0) d.put("armor", pick.nextInt(64));
        if (pick.nextBoolean()) d.put("ordered", true);
      }
      var m = animal(level, type, List.of(f, f), d, age(type, pick), pick.nextLong());
      level.entities.add(f);
      var kind = kinds.get(n % kinds.size());
      float amount = pick.nextInt(24) / 4F + 0.25F;
      var sources = level.damageSources();
      DamageSource source = switch (kind) {
        case "fall" -> sources.fall(); case "drown" -> sources.drown(); case "magic" -> sources.magic();
        case "in_fire" -> sources.inFire(); case "cactus" -> sources.cactus();
        case "player_attack" -> sources.playerAttack(f); default -> sources.generic();
      };
      var o = new JsonObject(); o.addProperty("type", type); o.add("before", state(m)); o.addProperty("kind", kind);
      o.addProperty("amount", Float.floatToRawIntBits(amount));
      o.addProperty("hurt", m.hurtServer(level, source, amount));
      o.add("after", state(m)); o.add("sounds", heard(level, m));
      if (type.equals(CUBE)) {
        o.add("eye", hex(f.getEyePosition())); o.add("feet", hex(f.position())); o.add("motion", hex(m.getDeltaMovement()));
        o.addProperty("yaw", f.getYRot()); o.addProperty("pitch", f.getXRot());
      }
      out.add(o);
    }
    return out;
  }

  static JsonArray packs(AnimalOracle.Farm level, String type) throws Exception {
    var out = new JsonArray();
    var biomes = List.of("minecraft:taiga", "minecraft:forest", "minecraft:snowy_taiga", "minecraft:grove", "minecraft:wooded_badlands",
        "minecraft:old_growth_pine_taiga", "minecraft:old_growth_spruce_taiga", "minecraft:bamboo_jungle", "minecraft:frozen_ocean", "minecraft:sparse_jungle", "minecraft:savanna_plateau");
    var difficulty = new net.minecraft.world.DifficultyInstance(net.minecraft.world.Difficulty.NORMAL, 0L, 0L, 0.0F);
    for (int n = 0; n < 45; n++) {
      clear(level);
      var biome = biomes.get(n % biomes.size());
      level.biome = level.named(biome);
      var o = new JsonObject(); o.addProperty("type", type); o.addProperty("biome", biome); o.addProperty("level_seed", level(level, n * 7919L));
      var members = new JsonArray();
      SpawnGroupData group = null;
      for (int i = 0; i < 8; i++) {
        var m = animal(level, type, List.of(), Map.of(), 0, n * 104729L + i * 31L);
        var row = new JsonObject(); row.addProperty("seed", AnimalOracle.seedOf(seedField, m));
        group = m.finalizeSpawn(level, difficulty, EntitySpawnReason.NATURAL, group);
        row.addProperty("seed_after", AnimalOracle.seedOf(seedField, m)); row.addProperty("level_seed_after", after(level));
        row.add("data", data(m)); row.addProperty("sound_variant", AnimalOracle.soundVariant(m));
        members.add(row);
      }
      o.add("members", members); out.add(o);
    }
    return out;
  }

  public static void main(String[] args) throws Exception {
    var lookup = AnimalOracle.boot();
    var level = AnimalOracle.farm(lookup);
    AnimalOracle.furnish(level, lookup);
    // A tame one that dies tells no owner: they have no connections.
    level.rules.set(net.minecraft.world.level.gamerules.GameRules.SHOW_DEATH_MESSAGES, false, null);
    seedField = MobAiOracle.field(net.minecraft.world.level.levelgen.LegacyRandomSource.class, "seed");
    var out = new JsonObject();
    var hands = new JsonArray(); var hits = new JsonArray();
    for (var type : ITEMS.keySet()) {
      boolean wolf = type.equals("minecraft:wolf");
      hands.addAll(hands(level, type, wolf ? 900 : 500)); hits.addAll(hits(level, type, wolf ? 700 : 200));
    }
    out.add("hands", hands); out.add("hits", hits); var packs = new JsonArray();
    for (var type : List.of("minecraft:wolf", "minecraft:fox", "minecraft:panda", "minecraft:polar_bear", CUBE)) packs.addAll(packs(level, type));
    out.add("packs", packs);
    Files.writeString(java.nio.file.Path.of(args[0]), new GsonBuilder().disableHtmlEscaping().serializeNulls().create().toJson(out));
    System.out.println("PASS: vanilla tame animals in " + out.getAsJsonArray("hands").size() + " hands, " + out.getAsJsonArray("hits").size() + " hits and "
        + out.getAsJsonArray("packs").size() + " packs.");
  }
}
