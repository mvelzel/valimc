import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.BlockPos;
import net.minecraft.core.UUIDUtil;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.core.registries.Registries;
import net.minecraft.nbt.*;
import net.minecraft.resources.*;
import net.minecraft.server.MinecraftServer;
import net.minecraft.server.level.ServerLevel;
import net.minecraft.util.ProblemReporter;
import net.minecraft.world.entity.*;
import net.minecraft.world.level.*;
import net.minecraft.world.level.chunk.LevelChunkSection;
import net.minecraft.world.level.chunk.PalettedContainerFactory;
import net.minecraft.world.level.chunk.status.ChunkStatus;
import net.minecraft.world.level.chunk.storage.*;
import net.minecraft.world.level.storage.*;

/**
 * Every living family to ValiMC and back (VMC-055b): a world of vanilla's with
 * a few chunks of each dimension, in which stand mobs of every living type.
 *
 * `generate DIR OUT` makes it. Of every type one is loaded with a value of its
 * own for every name its loading reads (`SAMPLES`; a name without one fails, as
 * does a value that leaves the save as a fresh mob's), and three are finalized
 * as natural spawns. Jockeys and mobs in boats and minecarts ride. OUT names the
 * world and each entity's type and dimension.
 *
 * `verify OUT EXPORTED DIR` has vanilla load the entities of ValiMC's export and
 * of the original alike, save both, and requires the same data, name by name,
 * and the same blocks and biomes, in the sections its dimension has.
 */
public class MobCrossingOracle {
  static final String WHO = "[I;1,2,3,4]", PLACE = "[I;5,70,-9]";
  static final String GLOBAL = "{dimension:\"minecraft:overworld\",pos:[I;5,70,-9]}";
  static final String OFFERS = "{Recipes:[{buy:{id:\"minecraft:emerald\",count:3},buyB:{id:\"minecraft:book\",count:1},sell:{id:\"minecraft:enchanted_book\",count:1,components:{\"minecraft:stored_enchantments\":{\"minecraft:mending\":1}}},uses:2,maxUses:12,rewardExp:1b,xp:5,priceMultiplier:0.2f,specialPrice:-1,demand:3}]}";
  static final String GOSSIPS = "[{Type:\"minor_negative\",Target:[I;1,2,3,4],Value:25},{Type:\"trading\",Target:[I;5,6,7,8],Value:4}]";
  static final Map<String, String> SAMPLES = new HashMap<>();
  static {
    String[] s = {
      "AbsorptionAmount", "3.0f", "Air", "120s", "CanPickUpLoot", "1b", "CustomName", "{text:\"Rex\",color:\"red\"}",
      "CustomNameVisible", "1b", "DeathLootTable", "\"minecraft:entities/cow\"", "DeathLootTableSeed", "77L", "DeathTime", "3s",
      "Fire", "60s", "Glowing", "1b", "HasVisualFire", "1b", "Health", "2.5f", "HurtTime", "4s", "Invulnerable", "1b",
      "LeftHanded", "1b", "Motion", "[0.1d,-0.2d,0.3d]", "NoAI", "1b", "NoGravity", "1b", "OnGround", "1b",
      "PersistenceRequired", "1b", "PortalCooldown", "150", "Rotation", "[90.0f,10.0f]", "Silent", "1b", "Tags", "[\"pet\",\"kept\"]",
      "TicksFrozen", "40", "data", "{pack:{level:3}}", "fall_distance", "1.5d", "home_radius", "12", "home_pos", PLACE,
      "last_hurt_by_player", WHO, "last_hurt_by_player_memory_time", "60", "leash", "{UUID:" + WHO + "}",
      "locator_bar_icon", "{style:\"minecraft:bowtie\",color:255}", "sleeping_pos", PLACE,
      "active_effects", "[{id:\"minecraft:speed\",amplifier:1b,duration:600,show_icon:1b,hidden_effect:{id:\"minecraft:speed\",duration:900,show_icon:1b}},{id:\"minecraft:glowing\",duration:-1,ambient:1b,show_particles:0b,show_icon:0b}]",
      "attributes", "[{id:\"minecraft:max_health\",base:40.0d,modifiers:[{id:\"pack:more\",amount:0.5d,operation:\"add_multiplied_base\"}]},{id:\"minecraft:movement_speed\",base:0.31d}]",
      "equipment", "{mainhand:{id:\"minecraft:iron_sword\",count:1,components:{\"minecraft:damage\":7}},head:{id:\"minecraft:iron_helmet\",count:1}}",
      "drop_chances", "{mainhand:1.0f,head:0.5f}",
      // Families' own.
      "Age", "-1200", "ForcedAge", "30", "AgeLocked", "1b", "InLove", "200", "LoveCause", WHO, "Owner", WHO, "Sitting", "1b",
      "CollarColor", "3b", "anger_end_time", "5000L", "angry_at", WHO, "FromBucket", "1b", "IsBaby", "1b",
      "CanBreakDoors", "1b", "InWaterTime", "100", "DrownedConversionTime", "250", "StrayConversionTime", "250", "FrostbiteConversionTime", "250",
      "item_based_steering", "{boosting:1b,boost_time:30,boost_time_total:300}", "FreezingTime", "90",
      "CanJoinRaid", "1b", "PatrolLeader", "1b", "Patrolling", "1b", "patrol_target", PLACE, "Wave", "2", "RaidId", "7",
      "SpellTicks", "20", "AttackTick", "5", "RoarTick", "6", "StunTick", "7", "Johnny", "1b",
      "Bred", "1b", "EatingHaystack", "1b", "Tame", "1b", "Temper", "40", "ChestedHorse", "1b", "Strength", "4",
      "Items", "[{Slot:1b,id:\"minecraft:apple\",count:3}]", "SkeletonTrap", "1b", "SkeletonTrapTime", "60", "DespawnDelay", "900",
      "Inventory", "[{id:\"minecraft:bread\",count:3}]", "DuplicationCooldown", "400L", "scute_time", "777", "state", "\"scared\"",
      "BatFlags", "1b", "sheared", "1b", "EggLayTime", "321", "IsChickenJockey", "1b", "next_weather_age", "12345L",
      "weather_state", "\"exposed\"", "ExplosionRadius", "5b", "Fuse", "25s", "ignited", "1b", "powered", "1b",
      "GotFish", "1b", "Moistness", "1000", "DragonDeathTime", "3", "DragonPhase", "3", "sitting_damage_received", "4.0f",
      "carriedBlockState", "{id:\"minecraft:oak_log\",properties:{axis:\"x\"}}", "Lifetime", "500", "Crouching", "1b", "Sleeping", "1b",
      "Trusted", "[[I;1,2,3,4]]", "Type", "\"snow\"", "ExplosionPower", "3b", "DarkTicksRemaining", "42",
      "HasLeftHorn", "0b", "HasRightHorn", "0b", "IsScreamingGoat", "1b", "CannotBeHunted", "1b", "IsImmuneToZombification", "1b",
      "TimeInOverworld", "80", "CannotHunt", "1b", "PlayerCreated", "1b", "Size", "2", "wasOnGround", "1b",
      "stew_effects", "[{id:\"minecraft:night_vision\",duration:100}]", "Trusting", "1b", "MainGene", "\"lazy\"", "HiddenGene", "\"playful\"",
      "anchor_pos", PLACE, "size", "3", "PuffState", "1", "MoreCarrotTicks", "20", "RabbitType", "3", "Color", "4b", "Sheared", "1b",
      "AttachFace", "2b", "Peek", "30b", "Pumpkin", "0b", "has_egg", "1b", "bound_pos", PLACE, "life_ticks", "300", "owner", WHO,
      "FoodLevel", "11b", "Gossips", GOSSIPS, "LastGossipDecay", "700L", "LastRestock", "800L", "Offers", OFFERS, "RestocksToday", "1",
      "VillagerData", "{type:\"minecraft:desert\",profession:\"minecraft:librarian\",level:3}", "VillagerDataFinalized", "1b", "Xp", "70",
      "wander_target", PLACE, "ConversionTime", "600", "ConversionPlayer", WHO,
      "anger", "{suspects:[{uuid:[I;1,2,3,4],anger:45}]}", "Invul", "50",
      // Of types ValiMC does not run yet.
      "CannotEnterHiveTicks", "50", "CropsGrownSincePollination", "4", "HasNectar", "1b", "HasStung", "1b", "TicksSincePollination", "60",
      "flower_pos", PLACE, "hive_pos", PLACE, "LastPoseTick", "-40L", "still_timeout", "9", "from_bucket", "1b", "fuse", "30s", "pickup_timer", "5",
      // An armour stand's; a mannequin's are none of a mob's.
      "DisabledSlots", "5", "Invisible", "1b", "Marker", "1b", "NoBasePlate", "1b", "Pose", "{Head:[10.0f,20.0f,30.0f]}", "ShowArms", "1b", "Small", "1b",
      // Where the name means something else.
      "horse/Variant", "258", "llama/Variant", "2", "trader_llama/Variant", "2", "parrot/Variant", "4", "axolotl/Variant", "2",
      "tropical_fish/Variant", "50790656", "salmon/type", "\"large\"", "mooshroom/Type", "\"brown\"", "copper_golem/state", "0",
      "bat/BatFlags", "0b",
      "copper_golem/PersistenceRequired", "0b",
      "elder_guardian/PersistenceRequired", "0b", "tadpole/Age", "1200", "zombie_villager/Xp", "71",
    };
    for (int i = 0; i < s.length; i += 2) SAMPLES.put(s[i], s[i + 1]);
  }

  /** Read, but of the moment, legacy, or given by something else than the mob: nothing to cross. */
  static final Set<String> PASSING = Set.of("FallFlying", "invulnerable_time", "current_impulse_context_reset_grace_time",
      "current_explosion_impact_pos", "last_hurt_by_mob", "ticks_since_last_hurt_by_mob", "listener", "AngerTime", "Team", "RaidId");
  /** What a mob saves as a fresh one: its time in water or snow it is not in, no memories, no motion, no choice of
   *  picking up, or an age a trader never has. */
  static final Set<String> INERT = Set.of("InWaterTime", "FreezingTime", "Brain", "shulker/Motion", "sulfur_cube/CanPickUpLoot",
      "allay/CanPickUpLoot", "dolphin/CanPickUpLoot", "fox/CanPickUpLoot", "panda/CanPickUpLoot", "piglin/CanPickUpLoot",
      "piglin_brute/CanPickUpLoot", "villager/CanPickUpLoot", "wandering_trader/Age", "camel/Tame", "camel_husk/Tame", "tadpole/FromBucket");

  static final Map<String, List<String>> ELSEWHERE = Map.of(
      "the_nether", List.of("blaze", "ghast", "hoglin", "magma_cube", "piglin", "piglin_brute", "strider", "wither_skeleton", "zombified_piglin", "zoglin", "happy_ghast"),
      "the_end", List.of("ender_dragon", "enderman", "endermite", "shulker"));
  static final List<List<String>> TREES = List.of(List.of("spider", "skeleton"), List.of("chicken", "zombie"), List.of("ravager", "pillager"),
      List.of("ravager", "evoker"), List.of("oak_boat", "villager", "cow"), List.of("minecart", "creeper"), List.of("skeleton_horse", "stray"),
      List.of("bamboo_chest_raft", "wolf"), List.of("strider", "zombified_piglin"), List.of("pig", "bat"));

  static ServerLevel level;
  static int made = 0;

  public static void main(String[] args) throws Exception {
    try {
      var server = CommandScriptOracle.boot(Path.of(args[args.length - 1].endsWith(".json") ? args[1] : args[3]));
      while (!server.isReady()) Thread.sleep(50);
      level = server.overworld();
      if (args[0].equals("generate")) generate(server, Path.of(args[1]).toAbsolutePath(), Path.of(args[2]));
      else verify(server, Path.of(args[1]), Path.of(args[2]));
    } catch (Throwable error) {
      error.printStackTrace();
      Runtime.getRuntime().halt(1);
    }
    System.out.flush();
    Runtime.getRuntime().halt(0);
  }

  // ---- generate ----

  static void generate(MinecraftServer server, Path dir, Path out) throws Exception {
    var world = dir.resolve("mobs");
    var facts = new JsonObject();
    facts.addProperty("world", world.toString());
    var rows = new JsonArray();
    var stored = server.submit(() -> {
      var entities = new TreeMap<String, List<CompoundTag>>();
      for (var dimension : List.of("overworld", "the_nether", "the_end")) {
        entities.put(dimension, new ArrayList<>());
        var at = server.getLevel(ResourceKey.create(Registries.DIMENSION, Identifier.withDefaultNamespace(dimension)));
        for (int x = 0; x < 4; x++) for (int z = 0; z < 4; z++) at.getChunk(x, z);
      }
      for (var type : BuiltInRegistries.ENTITY_TYPE) {
        var name = EntityType.getKey(type).getPath();
        if (Set.of("player", "mannequin").contains(name) || !(type.create(level, EntitySpawnReason.COMMAND) instanceof LivingEntity)) continue;
        var into = entities.get(dimension(name));
        into.add(save(place(sampled(type, name))));
        for (int i = 0; i < 3; i++) into.add(save(place(natural(type))));
      }
      for (var tree : TREES) {
        var vehicle = place(natural(type(tree.get(0))));
        for (var rider : tree.subList(1, tree.size())) {
          var on = place(natural(type(rider)));
          on.setPos(vehicle.getX(), vehicle.getY() + 0.5, vehicle.getZ());
          if (!on.startRiding(vehicle, true, false)) throw new AssertionError(rider + " does not ride " + tree.get(0));
        }
        entities.get(dimension(tree.get(0))).add(save(vehicle));
      }
      server.saveEverything(true, true, true);
      return entities;
    }).get();

    // Its own files: the saved chunks, and the mobs in them.
    var from = dir.resolve("world");
    Files.createDirectories(world);
    Files.copy(from.resolve("level.dat"), world.resolve("level.dat"));
    for (var entry : stored.entrySet()) {
      var regions = world.resolve("dimensions/minecraft/" + entry.getKey());
      Files.createDirectories(regions.resolve("region"));
      try (var files = Files.list(from.resolve("dimensions/minecraft/" + entry.getKey() + "/region"))) {
        for (var file : files.toList()) Files.copy(file, regions.resolve("region").resolve(file.getFileName()));
      }
      write(regions.resolve("entities"), entry.getValue());
      for (var tag : entry.getValue()) {
        var row = new JsonObject();
        row.addProperty("dimension", entry.getKey());
        row.addProperty("types", String.join(" ", types(tag)));
        rows.add(row);
      }
    }
    facts.add("entities", rows);
    Files.writeString(out, new GsonBuilder().setPrettyPrinting().create().toJson(facts) + "\n");
    System.out.println("PASS: a world with " + rows.size() + " entities of every living type");
  }

  static List<String> types(CompoundTag tag) {
    var out = new ArrayList<String>(List.of(tag.getStringOr("id", "")));
    tag.getListOrEmpty("Passengers").compoundStream().forEach(p -> out.addAll(types(p)));
    return out;
  }

  static String dimension(String type) {
    for (var entry : ELSEWHERE.entrySet()) if (entry.getValue().contains(type)) return entry.getKey();
    return "overworld";
  }

  static EntityType<?> type(String name) { return BuiltInRegistries.ENTITY_TYPE.getValue(Identifier.withDefaultNamespace(name)); }

  /** At a place and with an id of its own, inside the generated chunks. */
  static Entity place(Entity entity) {
    int n = made++;
    entity.setUUID(new UUID(0x1000_4000L + n, 0x8000_0000_0000_0000L | n));
    entity.setPos(1.5 + 2 * (n % 30), 100 + n / 900, 1.5 + 2 * (n / 30 % 30));
    return entity;
  }

  static Entity natural(EntityType<?> type) {
    var entity = type.create(level, EntitySpawnReason.NATURAL);
    entity.getRandom().setSeed(made * 31L + 7);
    level.getRandom().setSeed(made * 17L + 3);
    entity.setPos(8.5, 100, 8.5);
    if (entity instanceof Mob mob) mob.finalizeSpawn(level, level.getCurrentDifficultyAt(entity.blockPosition()), EntitySpawnReason.NATURAL, null);
    entity.stopRiding();
    return entity;
  }

  /** One of `type` with a value of its own for every name its loading reads. */
  static Entity sampled(EntityType<?> type, String name) {
    var given = new CompoundTag();
    var fresh = save(type.create(level, EntitySpawnReason.COMMAND));
    var problems = new TreeSet<String>();
    // Some names are read only when another has its value.
    for (int pass = 0; pass < 3; pass++) {
      var names = new TreeSet<String>();
      type.create(level, EntitySpawnReason.COMMAND)
          .load(SavedDataOracle.noting(TagValueInput.create(ProblemReporter.DISCARDING, level.registryAccess(), given), names));
      names.removeAll(PASSING);
      names.removeAll(Set.of("UUID", "Pos"));
      for (var key : names) {
        if (given.contains(key)) continue;
        var tag = sample(name, key);
        if (tag == null) problems.add("no sample for " + name + "/" + key);
        else given.put(key, tag);
      }
    }
    var entity = type.create(level, EntitySpawnReason.COMMAND);
    entity.load(TagValueInput.create(ProblemReporter.DISCARDING, level.registryAccess(), given));
    var saved = save(entity);
    for (var key : given.keySet())
      if (Objects.equals(saved.get(key), fresh.get(key)) && !INERT.contains(name + "/" + key) && !INERT.contains(key))
        problems.add(name + "/" + key + " leaves the save as it was: " + saved.get(key));
    if (!problems.isEmpty()) System.err.println(String.join("\n", problems));
    failed |= !problems.isEmpty();
    return entity;
  }

  static boolean failed = false;

  static Tag sample(String type, String key) {
    try {
      if (key.equals("Brain")) return brain();
      var text = SAMPLES.getOrDefault(type + "/" + key, SAMPLES.get(key));
      if (text != null) return TagParser.parseCompoundFully("{v:" + text + "}").get("v");
      if (key.equals("variant") || key.equals("sound_variant")) {
        ResourceKey<net.minecraft.core.Registry<Object>> registry = ResourceKey.createRegistryKey(Identifier.withDefaultNamespace(type + "_" + key));
        var ids = level.registryAccess().lookupOrThrow(registry).keySet().stream().map(Identifier::toString).sorted().toList();
        return StringTag.valueOf(ids.getLast());
      }
      return null;
    } catch (Exception error) { throw new IllegalStateException(type + "/" + key, error); }
  }

  /** Every memory vanilla saves: a brain keeps those it has. */
  static CompoundTag brain() throws Exception {
    var memories = new CompoundTag();
    for (var type : BuiltInRegistries.MEMORY_MODULE_TYPE) {
      if (type.getCodec().isEmpty()) continue;
      var id = BuiltInRegistries.MEMORY_MODULE_TYPE.getKey(type).toString();
      for (var value : List.of("{}", "1b", "300", "300L", PLACE, WHO, GLOBAL, "[" + GLOBAL + "]")) {
        var tag = TagParser.parseCompoundFully("{value:" + value + ",ttl:900L}");
        var read = type.getCodec().get().parse(level.registryAccess().createSerializationContext(NbtOps.INSTANCE), tag);
        if (read.isError() || !Objects.equals(write(type, read.getOrThrow()), tag)) continue;
        // An allay does not forget what it likes.
        if (id.contains(":liked_") && !id.endsWith("ticks")) tag.remove("ttl");
        memories.put(id, tag);
      }
      if (!memories.contains(id)) throw new AssertionError("no sample for the memory " + id);
    }
    var brain = new CompoundTag();
    brain.put("memories", memories);
    return brain;
  }

  @SuppressWarnings({"unchecked", "rawtypes"})
  static Tag write(net.minecraft.world.entity.ai.memory.MemoryModuleType type, Object value) {
    return (Tag) ((com.mojang.serialization.Codec) type.getCodec().get())
        .encodeStart(level.registryAccess().createSerializationContext(NbtOps.INSTANCE), value).getOrThrow();
  }

  // ---- verify ----

  static void verify(MinecraftServer server, Path factsPath, Path exported) throws Exception {
    var world = Path.of(JsonParser.parseString(Files.readString(factsPath)).getAsJsonObject().get("world").getAsString());
    var differences = new ArrayList<String>();
    int entities = 0, chunks = 0;
    for (var dimension : List.of("overworld", "the_nether", "the_end")) {
      var key = ResourceKey.create(Registries.DIMENSION, Identifier.withDefaultNamespace(dimension));
      var theirs = world.resolve("dimensions/minecraft/" + dimension);
      var ours = exported.resolve("dimensions/minecraft/" + dimension);
      var before = blocks(server.getLevel(key), theirs.resolve("region"));
      var after = blocks(server.getLevel(key), ours.resolve("region"));
      for (var entry : before.entrySet())
        if (!entry.getValue().equals(after.get(entry.getKey()))) differences.add(dimension + " chunk " + entry.getKey() + ": blocks differ");
      if (before.size() < 16) throw new AssertionError("too few chunks in " + dimension + ": " + before.size());
      chunks += before.size();
      var original = reloaded(server, theirs.resolve("entities"));
      var crossed = reloaded(server, ours.resolve("entities"));
      entities += original.size();
      for (var entry : original.entrySet()) {
        var other = crossed.get(entry.getKey());
        if (other == null) differences.add(entry.getValue().getStringOr("id", "?") + " " + entry.getKey() + " is gone");
        else compare(entry.getValue().getStringOr("id", "?"), entry.getValue(), other, differences);
      }
      if (crossed.size() != original.size()) differences.add(dimension + ": " + crossed.size() + " entities for " + original.size());
    }
    if (!differences.isEmpty()) throw new AssertionError(differences.size() + " differences:\n" + String.join("\n", differences));
    System.out.println("PASS: vanilla loads the " + entities + " entities and " + chunks + " chunks of three dimensions ValiMC exports as it loads its own");
  }

  static void compare(String where, CompoundTag theirs, CompoundTag ours, List<String> differences) {
    var keys = new TreeSet<>(theirs.keySet());
    keys.addAll(ours.keySet());
    keys.removeAll(PASSING);
    for (var key : keys) {
      if (key.equals("Passengers")) {
        var a = theirs.getListOrEmpty(key).compoundStream().toList();
        var b = ours.getListOrEmpty(key).compoundStream().toList();
        if (a.size() != b.size()) differences.add(where + ": " + b.size() + " riders for " + a.size());
        else for (int i = 0; i < a.size(); i++) compare(where + " > " + a.get(i).getStringOr("id", "?"), a.get(i), b.get(i), differences);
      } else if (!Objects.equals(theirs.get(key), ours.get(key)))
        differences.add(where + "/" + key + ":\n   vanilla " + theirs.get(key) + "\n   valimc  " + ours.get(key));
    }
  }

  /** The stored entities as vanilla saves them again once loaded, by id. */
  static Map<String, CompoundTag> reloaded(MinecraftServer server, Path dir) throws Exception {
    var stored = new ArrayList<CompoundTag>();
    for (var file : AnvilContentOracle.files(dir))
      for (var chunk : AnvilContentOracle.chunks(new RegionStorageInfo("oracle", Level.OVERWORLD, "entities"), file))
        stored.addAll(chunk.getValue().getListOrEmpty("Entities").compoundStream().toList());
    return server.submit(() -> {
      var out = new TreeMap<String, CompoundTag>();
      for (var tag : stored) {
        var entity = EntityType.loadEntityRecursive(
            TagValueInput.create(ProblemReporter.DISCARDING, level.registryAccess(), tag), level, EntitySpawnReason.LOAD, e -> e);
        if (entity == null) throw new AssertionError("vanilla does not load " + tag);
        out.put(entity.getStringUUID(), save(entity));
      }
      return out;
    }).get();
  }

  /** Per full chunk what stands in each of the dimension's sections, and which it saves. */
  static Map<String, List<String>> blocks(ServerLevel level, Path dir) throws Exception {
    var factory = PalettedContainerFactory.create(level.registryAccess());
    var out = new TreeMap<String, List<String>>();
    for (var file : AnvilContentOracle.files(dir))
      for (var chunk : AnvilContentOracle.chunks(new RegionStorageInfo("oracle", level.dimension(), "chunk"), file)) {
        if (SerializableChunkData.getChunkStatusFromTag(chunk.getValue()) != ChunkStatus.FULL) continue;
        var sections = new TreeMap<Integer, LevelChunkSection>();
        for (var section : SerializableChunkData.parse(level, factory, chunk.getValue()).sectionData())
          if (section.chunkSection() != null) sections.put(section.y(), section.chunkSection());
        var facts = new ArrayList<String>(List.of("from " + chunk.getValue().getIntOr("yPos", 99)));
        for (var entry : sections.entrySet()) facts.add(entry.getKey() + " " + ChunkOracle.digest(entry.getValue()));
        out.put(chunk.getKey().toString(), facts);
      }
    return out;
  }

  // ---- both ----

  static CompoundTag save(Entity entity) {
    var saved = TagValueOutput.createWithContext(ProblemReporter.DISCARDING, level.registryAccess());
    if (!entity.save(saved)) throw new AssertionError("not saved: " + entity);
    var tag = saved.buildResult();
    sort(tag);
    return tag;
  }

  /** Attributes, effects and gossips are saved in the order of a hash. */
  static void sort(CompoundTag tag) {
    for (var key : List.of("attributes", "active_effects", "Gossips")) {
      if (!tag.contains(key)) continue;
      var sorted = new ArrayList<>(tag.getListOrEmpty(key).compoundStream().toList());
      sorted.sort(Comparator.comparing(CompoundTag::toString));
      var list = new ListTag();
      list.addAll(sorted);
      tag.put(key, list);
    }
    tag.getListOrEmpty("Passengers").compoundStream().forEach(MobCrossingOracle::sort);
  }

  static void write(Path dir, List<CompoundTag> entities) throws Exception {
    if (failed) throw new AssertionError("samples to mend, above");
    Files.createDirectories(dir);
    var chunks = new TreeMap<ChunkPos, ListTag>(Comparator.comparingLong(ChunkPos::pack));
    for (var tag : entities) {
      var at = tag.getListOrEmpty("Pos");
      chunks.computeIfAbsent(new ChunkPos((int) at.getDoubleOr(0, 0) >> 4, (int) at.getDoubleOr(2, 0) >> 4), k -> new ListTag()).add(tag);
    }
    try (var region = new RegionFile(new RegionStorageInfo("oracle", Level.OVERWORLD, "entities"), dir.resolve("r.0.0.mca"), dir, true)) {
      for (var entry : chunks.entrySet()) {
        var root = NbtUtils.addCurrentDataVersion(new CompoundTag());
        root.put("Entities", entry.getValue());
        root.store("Position", ChunkPos.CODEC, entry.getKey());
        try (var stream = region.getChunkDataOutputStream(entry.getKey())) { NbtIo.write(root, stream); }
      }
    }
  }
}
