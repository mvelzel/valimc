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
import net.minecraft.world.item.ItemStack;
import net.minecraft.world.level.GameType;
import net.minecraft.world.phys.Vec3;

/**
 * One wolf at a time (VMC-043g), beside `AnimalOracle`'s ticking ones:
 * `hands`, a player's use of an item (or nothing) on wolves of every state
 * (wild, its own, another's; sitting, hurt, armoured, a pup); `hits`, damage
 * of several kinds on wolves with and without armour; `packs`, eight wolves
 * finishing their spawn as one group in a biome. Each with what it left of
 * the wolf, its sounds and events, and its random.
 */
public class WolfOracle {
  static final List<String> ITEMS = List.of("minecraft:air", "minecraft:bone", "minecraft:beef", "minecraft:rotten_flesh",
      "minecraft:rabbit_stew", "minecraft:cod", "minecraft:red_dye", "minecraft:blue_dye", "minecraft:wolf_armor",
      "minecraft:armadillo_scute", "minecraft:shears", "minecraft:stick");
  static java.lang.reflect.Field seedField;

  static JsonArray heard(AnimalOracle.Farm level, Mob m) {
    var out = new JsonArray();
    level.sounds.getOrDefault(m, List.of()).forEach(out::add);
    return out;
  }

  static long level(AnimalOracle.Farm level, long seed) throws Exception {
    MobAiOracle.unsafe.putObject(level, MobAiOracle.unsafe.objectFieldOffset(net.minecraft.world.level.Level.class.getDeclaredField("random")),
        net.minecraft.util.RandomSource.create(seed));
    return after(level);
  }

  static long after(AnimalOracle.Farm level) throws Exception {
    return ((java.util.concurrent.atomic.AtomicLong)seedField.get(level.getRandom())).get();
  }

  static Mob wolf(AnimalOracle.Farm level, List<? extends LivingEntity> players, Map<String, Object> data, int age, long seed) throws Exception {
    var m = MobAiOracle.mob("minecraft:wolf", level);
    var at = new Vec3(.5, 64, .5);
    AnimalOracle.setup(m, new AnimalOracle.Beast("minecraft:wolf", at, 0, seed, age, data), players);
    m.snapTo(at.x, at.y, at.z, 0, 0);
    m.setSilent(false);
    // Ticked before: what it puts on is heard.
    MobAiOracle.field(Entity.class, "firstTick").setBoolean(m, false);
    m.getRandom().setSeed(seed);
    level.entities.add(m);
    return m;
  }

  static void clear(AnimalOracle.Farm level) {
    level.entities.clear(); level.sounds.clear(); level.ids = 0; level.time = 1000L;
    level.edits = new ArrayList<>(); level.added = new ArrayList<>();
  }

  static JsonObject state(Mob m) throws Exception {
    var o = new JsonObject(); o.add("data", AnimalOracle.data(m)); o.addProperty("health", m.getHealth());
    o.addProperty("maximum", m.getAttributeBaseValue(Attributes.MAX_HEALTH));
    o.addProperty("seed", AnimalOracle.seedOf(seedField, m));
    return o;
  }

  static JsonArray hands(AnimalOracle.Farm level) throws Exception {
    var out = new JsonArray();
    var pick = new Random(91L);
    for (int n = 0; n < 900; n++) {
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
        players.add(player);
      }
      var f = players.get(0);
      f.snapTo(1.5, 64, 1.5, 0, 0);
      boolean sneaking = pick.nextInt(5) == 0;
      f.setShiftKeyDown(sneaking);
      var item = ITEMS.get(n % ITEMS.size());
      var stack = item.equals("minecraft:air") ? ItemStack.EMPTY
          : new ItemStack(BuiltInRegistries.ITEM.getValue(Identifier.parse(item)), 1);
      if (stack.isStackable()) stack.setCount(1 + pick.nextInt(3));
      if (item.equals("minecraft:wolf_armor")) stack.setDamageValue(pick.nextInt(40));
      f.setItemInHand(InteractionHand.MAIN_HAND, stack);
      var d = new HashMap<String, Object>();
      int whose = pick.nextInt(6);
      if (whose < 5) {
        d.put("owner", whose == 4 ? 1 : 0);
        d.put("collar", pick.nextInt(3) == 0 ? 11 : 14);
        if (pick.nextBoolean()) d.put("ordered", true);
        if (pick.nextBoolean()) d.put("armor", pick.nextInt(60));
        if (pick.nextBoolean()) d.put("health", 1.0F + pick.nextInt(39));
      }
      var m = wolf(level, players, d, pick.nextInt(6) == 0 ? -12000 : 0, pick.nextLong());
      level.entities.addAll(players);
      var o = new JsonObject(); o.add("before", state(m)); o.addProperty("mode", mode); o.addProperty("sneaking", sneaking);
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

  static JsonArray hits(AnimalOracle.Farm level) throws Exception {
    var out = new JsonArray();
    var pick = new Random(92L);
    var kinds = List.of("generic", "fall", "drown", "magic", "in_fire", "cactus", "player_attack");
    for (int n = 0; n < 700; n++) {
      clear(level); level(level, n);
      var f = new MobAiOracle.Fighter(level, 1, GameType.SURVIVAL);
      f.snapTo(3.5, 64, 2.5, 0, 0);
      var d = new HashMap<String, Object>();
      if (pick.nextInt(5) > 0) {
        d.put("owner", 0);
        if (pick.nextInt(3) > 0) d.put("armor", pick.nextInt(64));
        if (pick.nextBoolean()) d.put("ordered", true);
      }
      var m = wolf(level, List.of(f), d, pick.nextInt(6) == 0 ? -12000 : 0, pick.nextLong());
      level.entities.add(f);
      var kind = kinds.get(n % kinds.size());
      float amount = pick.nextInt(24) / 4F + 0.25F;
      var sources = level.damageSources();
      DamageSource source = switch (kind) {
        case "fall" -> sources.fall(); case "drown" -> sources.drown(); case "magic" -> sources.magic();
        case "in_fire" -> sources.inFire(); case "cactus" -> sources.cactus();
        case "player_attack" -> sources.playerAttack(f); default -> sources.generic();
      };
      var o = new JsonObject(); o.add("before", state(m)); o.addProperty("kind", kind);
      o.addProperty("amount", Float.floatToRawIntBits(amount));
      o.addProperty("hurt", m.hurtServer(level, source, amount));
      o.add("after", state(m)); o.add("sounds", heard(level, m));
      out.add(o);
    }
    return out;
  }

  static JsonArray packs(AnimalOracle.Farm level) throws Exception {
    var out = new JsonArray();
    var biomes = List.of("minecraft:taiga", "minecraft:forest", "minecraft:snowy_taiga", "minecraft:grove", "minecraft:wooded_badlands",
        "minecraft:old_growth_pine_taiga", "minecraft:old_growth_spruce_taiga", "minecraft:sparse_jungle", "minecraft:savanna_plateau");
    var difficulty = new net.minecraft.world.DifficultyInstance(net.minecraft.world.Difficulty.NORMAL, 0L, 0L, 0.0F);
    for (int n = 0; n < 45; n++) {
      clear(level);
      var biome = biomes.get(n % biomes.size());
      level.biome = level.named(biome);
      var o = new JsonObject(); o.addProperty("biome", biome); o.addProperty("level_seed", level(level, n * 7919L));
      var members = new JsonArray();
      SpawnGroupData group = null;
      for (int i = 0; i < 8; i++) {
        var m = wolf(level, List.of(), Map.of(), 0, n * 104729L + i * 31L);
        var row = new JsonObject(); row.addProperty("seed", AnimalOracle.seedOf(seedField, m));
        group = m.finalizeSpawn(level, difficulty, EntitySpawnReason.NATURAL, group);
        row.addProperty("seed_after", AnimalOracle.seedOf(seedField, m)); row.addProperty("level_seed_after", after(level));
        row.add("data", AnimalOracle.data(m)); row.addProperty("sound_variant", AnimalOracle.soundVariant(m));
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
    seedField = MobAiOracle.field(net.minecraft.world.level.levelgen.LegacyRandomSource.class, "seed");
    var out = new JsonObject();
    out.add("hands", hands(level)); out.add("hits", hits(level)); out.add("packs", packs(level));
    Files.writeString(java.nio.file.Path.of(args[0]), new GsonBuilder().disableHtmlEscaping().serializeNulls().create().toJson(out));
    System.out.println("PASS: vanilla wolves in " + out.getAsJsonArray("hands").size() + " hands, " + out.getAsJsonArray("hits").size() + " hits and "
        + out.getAsJsonArray("packs").size() + " packs.");
  }
}
