import com.google.gson.*;
import com.mojang.authlib.GameProfile;
import com.mojang.serialization.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.UUIDUtil;
import net.minecraft.core.registries.*;
import net.minecraft.nbt.*;
import net.minecraft.network.Connection;
import net.minecraft.network.protocol.PacketFlow;
import net.minecraft.resources.*;
import net.minecraft.server.MinecraftServer;
import net.minecraft.server.bossevents.CustomBossEvents;
import net.minecraft.server.level.*;
import net.minecraft.server.network.*;
import net.minecraft.util.ProblemReporter;
import net.minecraft.world.*;
import net.minecraft.world.clock.*;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.projectile.throwableitemprojectile.ThrownEnderpearl;
import net.minecraft.world.entity.raid.Raids;
import net.minecraft.world.level.*;
import net.minecraft.world.level.border.WorldBorder;
import net.minecraft.world.level.dimension.end.EnderDragonFight;
import net.minecraft.world.level.gamerules.GameRuleMap;
import net.minecraft.world.level.levelgen.WorldGenSettings;
import net.minecraft.world.level.saveddata.*;
import net.minecraft.world.level.saveddata.maps.*;
import net.minecraft.world.level.storage.*;
import net.minecraft.world.level.timers.TimerQueue;
import net.minecraft.world.scores.ScoreboardSaveData;

/**
 * Players and world data to ValiMC and back (VMC-055c): a world in which
 * vanilla saved every file it keeps outside its regions, none as in a new world.
 *
 * `generate DIR OUT` makes it, by commands and vanilla's own codecs. A field of a
 * file that is as in a new world fails, unless `USUAL` names it. Of its players one is loaded
 * with a value of its own for every name its loading reads (a name without a
 * sample fails), others are fresh, in a boat, in a boat behind another rider
 * and asleep.
 *
 * `verify OUT EXPORTED BARE DIR` has vanilla load each file of ValiMC's export
 * and of the original alike, save both, and requires the same data, name by name.
 * BARE is an export without what the import kept: there may only be missing what
 * `KEPT` names, which is what ValiMC does not hold itself.
 */
public class WorldCrossingOracle {
  static final String WHO = "[I;1,2,3,4]", PLACE = "[I;5,70,-9]";
  static final String SHULKER = "{Slot:%db,id:\"minecraft:shulker_box\",count:1,components:{\"minecraft:container\":[{slot:3,item:{id:\"minecraft:diamond\",count:5}}],\"minecraft:custom_name\":\"Box\"}}";
  /** A player's names; the others are a mob's (`MobCrossingOracle`). */
  static final Map<String, String> SAMPLES = new HashMap<>();
  static {
    String[] s = {
      "Dimension", "\"minecraft:the_nether\"", "Pos", "[4.5d,71.25d,6.5d]", "Air", "120s", "sleeping_pos", PLACE, "Health", "12.5f",
      "Inventory", "[{Slot:0b,id:\"minecraft:diamond_sword\",count:1,components:{\"minecraft:damage\":9,\"minecraft:enchantments\":{\"minecraft:sharpness\":4}}},{Slot:8b,id:\"minecraft:bread\",count:7},{Slot:9b,id:\"minecraft:stick\",count:64}," + SHULKER.formatted(35) + "]",
      "EnderItems", "[{Slot:0b,id:\"minecraft:elytra\",count:1}," + SHULKER.formatted(26) + "]",
      "equipment", "{head:{id:\"minecraft:turtle_helmet\",count:1},chest:{id:\"minecraft:elytra\",count:1,components:{\"minecraft:damage\":3}},legs:{id:\"minecraft:iron_leggings\",count:1},feet:{id:\"minecraft:leather_boots\",count:1,components:{\"minecraft:dyed_color\":255}},offhand:{id:\"minecraft:shield\",count:1}}",
      "SelectedItemSlot", "4", "SleepTimer", "30s", "XpP", "0.25f", "XpLevel", "7", "XpTotal", "160", "XpSeed", "-12345", "Score", "160",
      "foodLevel", "11", "foodTickTimer", "33", "foodSaturationLevel", "2.5f", "foodExhaustionLevel", "1.25f",
      "abilities", "{invulnerable:1b,flying:1b,mayfly:1b,instabuild:1b,mayBuild:1b,flySpeed:0.1f,walkSpeed:0.1f}",
      "LastDeathLocation", "{dimension:\"minecraft:the_end\",pos:" + PLACE + "}",
      "warden_spawn_tracker", "{ticks_since_last_warning:55,warning_level:2,cooldown_ticks:66}", "entered_nether_pos", "[1.5d,64.0d,-2.5d]",
      "seenCredits", "1b", "recipeBook", "{recipes:[\"minecraft:stick\",\"minecraft:torch\"],toBeDisplayed:[\"minecraft:torch\"],isGuiOpen:1b,isFilteringCraftable:1b,isFurnaceGuiOpen:1b,isFurnaceFilteringCraftable:1b,isBlastingFurnaceGuiOpen:1b,isBlastingFurnaceFilteringCraftable:1b,isSmokerGuiOpen:1b,isSmokerFilteringCraftable:1b}",
      "respawn", "{dimension:\"minecraft:the_nether\",pos:" + PLACE + ",yaw:45.0f,pitch:10.0f,forced:1b}",
      "spawn_extra_particles_on_fall", "1b", "raid_omen_position", PLACE, "post_effects", "[\"minecraft:creeper\"]",
      "playerGameType", "1", "previousPlayerGameType", "3",
      "FallFlying", "1b", "ender_pearls", "[{id:\"minecraft:ender_pearl\",UUID:[I;7,7,7,7],Owner:[I;0,1,0,1],HasBeenShot:1b,Pos:[4.5d,90.0d,4.5d],ender_pearl_dimension:\"minecraft:overworld\"}]",
      "attributes", "[{id:\"minecraft:max_health\",base:40.0d},{id:\"minecraft:armor\",base:0.0d,modifiers:[{id:\"pack:more\",amount:0.5d,operation:\"add_value\"}]}]",
      "RootVehicle", "{Attach:[I;6,6,6,6],Entity:{id:\"minecraft:horse\",UUID:[I;6,6,6,6],Pos:[4.5d,71.0d,6.5d],Health:9.0f}}",
    };
    for (int i = 0; i < s.length; i += 2) SAMPLES.put(s[i], s[i + 1]);
  }

  /** Over by the time a player is back, or worked out from the rest as it joins: nothing to cross. `Score` is the
   *  experience's total here, `Invulnerable` is not a player's to have. */
  static final Set<String> PASSING = Set.of("invulnerable_time", "current_impulse_context_reset_grace_time",
      "current_explosion_impact_pos", "last_explosion_impact_pos", "last_hurt_by_mob", "ticks_since_last_hurt_by_mob", "last_hurt_by_player",
      "last_hurt_by_player_memory_time", "SleepTimer", "OnGround", "Invulnerable", "spawn_extra_particles_on_fall", "Brain", "Team");
  /** Not so for who rides; `players` has another with it. */
  static final Set<String> RIDING = Set.of("sleeping_pos", "Motion");
  /** What only the kept files hold. */
  static final Set<String> KEPT = Set.of("player/ender_pearls", "player/post_effects", "player/recipeBook/toBeDisplayed",
      "player/recipeBook/isGuiOpen", "player/recipeBook/isFilteringCraftable", "player/recipeBook/isFurnaceGuiOpen",
      "player/recipeBook/isFurnaceFilteringCraftable", "player/recipeBook/isBlastingFurnaceGuiOpen",
      "player/recipeBook/isBlastingFurnaceFilteringCraftable", "player/recipeBook/isSmokerGuiOpen",
      "player/recipeBook/isSmokerFilteringCraftable", "player/abilities/flySpeed",
      "player/data", "player/locator_bar_icon", "player/CustomName", "player/CustomNameVisible", "player/Glowing",
      "player/HasVisualFire", "player/NoGravity", "player/Silent",
      "level.dat/LevelName", "level.dat/ServerBrands", "level.dat/version_history", "level.dat/allowCommands",
      "level.dat/WasModded", "level.dat/difficulty_settings/hardcore", "wandering_trader.dat");
  /** As in a new world: of one kind for all, or none ever others. */
  static final Set<String> USUAL = Set.of("world_gen_settings.dat", "ender_dragon_fight.dat/gateways", "raids.dat/next_id");

  static MinecraftServer server;
  static final List<String> problems = new ArrayList<>();

  public static void main(String[] args) throws Exception {
    try {
      var generate = args[0].equals("generate");
      var dir = Path.of(generate ? args[1] : args[4]);
      if (generate) {
        var pack = dir.resolve("world/datapacks/crossing");
        Files.createDirectories(pack.resolve("data/pack/function"));
        Files.writeString(pack.resolve("pack.mcmeta"), "{\"pack\":{\"description\":\"x\",\"min_format\":1,\"max_format\":9999}}");
        Files.writeString(pack.resolve("data/pack/function/later.mcfunction"), "say later\n");
      }
      server = CommandScriptOracle.boot(dir);
      while (!server.isReady()) Thread.sleep(50);
      MobCrossingOracle.level = server.overworld();
      if (generate) generate(dir.toAbsolutePath(), Path.of(args[2]));
      else verify(Path.of(args[1]), Path.of(args[2]), Path.of(args[3]));
    } catch (Throwable error) {
      error.printStackTrace();
      Runtime.getRuntime().halt(1);
    }
    System.out.flush();
    Runtime.getRuntime().halt(0);
  }

  // ---- generate ----

  static final List<String> COMMANDS = List.of(
      "gamerule advance_weather false", "gamerule natural_health_regeneration false", "gamerule keep_inventory true",
      "gamerule random_tick_speed 9", "gamerule max_entity_cramming 11", "weather thunder 700s", "difficulty hard", "defaultgamemode adventure",
      "setworldspawn 12 80 -7 90 10",
      "worldborder center 20 -30", "worldborder set 900", "worldborder set 500 600", "worldborder damage amount 0.7", "worldborder damage buffer 3",
      "worldborder warning distance 11", "worldborder warning time 44", "execute in minecraft:the_nether run worldborder set 1234",
      "execute in minecraft:the_end run worldborder center 5 5", "forceload add 0 0 40 40", "execute in minecraft:the_nether run forceload add 100 100",
      "random reset * 77 false true", "random roll 1..100 pack:dice", "random roll 1..100 pack:other", "stopwatch create pack:lap",
      "schedule function pack:later 900s", "bossbar add pack:bar {text:\"Bar\",color:\"red\"}", "bossbar set pack:bar value 37", "bossbar set pack:bar color blue",
      "data merge storage pack:store {a:{b:[1,2,3]},c:\"d\"}",
      "scoreboard objectives add points dummy {text:\"Points\"}", "scoreboard objectives setdisplay sidebar points", "scoreboard players set Alex points 41",
      "team add reds", "team modify reds color red", "team modify reds friendlyFire false", "team join reds Alex");

  static void generate(Path dir, Path out) throws Exception {
    server.submit(() -> { try { fill(); } catch (Exception e) { throw new RuntimeException(e); } }).get();
    var world = dir.resolve("world");
    var players = new JsonArray();
    server.submit(() -> {
      try {
        for (var entry : players().entrySet()) {
          var id = entry.getKey();
          write(world.resolve("players/data/" + id + ".dat"), entry.getValue());
          write(world, "players/stats/" + id + ".json", "{\"stats\":{\"minecraft:custom\":{\"minecraft:jump\":12,\"minecraft:play_time\":3456},\"minecraft:mined\":{\"minecraft:stone\":5}},\"DataVersion\":" + version() + "}");
          write(world, "players/advancements/" + id + ".json", "{\"minecraft:story/mine_stone\":{\"criteria\":{\"get_stone\":\"2026-01-02 03:04:05 +0000\"},\"done\":true},\"pack:own\":{\"criteria\":{\"any\":\"2026-01-02 03:04:05 +0000\"}},\"DataVersion\":" + version() + "}");
          players.add(id.toString());
        }
      } catch (Exception e) { throw new RuntimeException(e); }
    }).get();
    server.submit(() -> server.saveEverything(true, true, true)).get();

    // Nothing as in a new world, or what is said of it here is not checked.
    int files = 0;
    for (var file : dataFiles(world)) {
      var name = file.getFileName().toString();
      var type = type(world, file);
      var fresh = name.matches("\\d+.dat") || name.equals("ender_dragon_fight.dat") || USUAL.contains(name) ? new CompoundTag() : saved(type, type.constructor().get());
      var data = again(world, file);
      files++;
      for (var key : data.keySet())
        if (Objects.equals(data.get(key), fresh.get(key)) && !USUAL.contains(name + "/" + key))
          if (name.equals("ender_dragon_fight.dat") || !file.toString().contains("the_nether") && !file.toString().contains("the_end")) problems.add(world.relativize(file) + "/" + key + " is as in a new world: " + data.get(key));
    }
    if (!problems.isEmpty()) throw new AssertionError(String.join("\n", problems));
    var facts = new JsonObject();
    facts.addProperty("world", world.toString());
    facts.add("players", players);
    Files.writeString(out, new GsonBuilder().setPrettyPrinting().create().toJson(facts) + "\n");
    System.out.println("PASS: a world with " + files + " files of world data and " + players.size() + " players");
  }

  static void fill() throws Exception {
    for (var command : List.of("tick freeze", "gamerule spawn_mobs false")) run(command);
    for (var level : server.getAllLevels()) for (int x = 0; x < 3; x++) for (int z = 0; z < 3; z++) level.getChunk(x, z);
    COMMANDS.forEach(WorldCrossingOracle::run);
    ((ServerLevelData) server.overworld().getLevelData()).setGameTime(987_654L);
    server.getWeatherData().setClearWeatherTime(321);
    var clocks = server.clockManager();
    long at = 13_000;
    for (var clock : server.registryAccess().lookupOrThrow(Registries.WORLD_CLOCK).listElements().toList()) {
      clocks.setTotalTicks(clock, at += 24_000);
      clocks.setRate(clock, 0.5f);
      clocks.setPaused(clock, true);
    }
    var data = server.getDataStorage();
    set(data, WanderingTraderData.TYPE, "{spawn_delay:1200,spawn_chance:50}");
    var map = MapItemSavedData.createFresh(100, 200, (byte) 2, false, true, Level.NETHER);
    for (int i = 0; i < map.colors.length; i++) map.colors[i] = (byte) (i * 31 >> 3);
    data.set(MapItemSavedData.type(new MapId(0)), map.locked());
    data.set(MapIndex.TYPE, new MapIndex(4));
    set(server.overworld().getDataStorage(), Raids.TYPE, "{raids:[{id:1,started:1b,active:1b,ticks_active:400L,raid_omen_level:2,groups_spawned:3,cooldown_ticks:17,post_raid_ticks:4,total_health:33.5f,group_count:5,status:\"ongoing\",center:[I;8,70,8],heroes_of_the_village:[[I;1,2,3,4]]}],next_id:2,tick:140}");
    set(server.getLevel(Level.END).getDataStorage(), EnderDragonFight.TYPE, "{needs_state_scanning:0b,dragon_killed:1b,previously_killed:1b,respawn_stage:\"summoning_pillars\",respawn_time:21,exit_portal_location:[I;0,62,0],gateways:[I;4,9,1],respawn_crystals:[[I;3,3,3,3],[I;4,4,4,4]]}");
  }

  static void run(String command) {
    for (var result : CommandScriptOracle.execute(server, command).getAsJsonArray("results"))
      if (result.getAsJsonArray().get(0).getAsBoolean()) return;
    problems.add("does not run: " + command);
  }

  static <T extends SavedData> void set(SavedDataStorage storage, SavedDataType<T> type, String text) throws Exception {
    storage.set(type, type.codec().parse(ops(), TagParser.parseCompoundFully(text)).getOrThrow());
  }

  /** The files of players, by id. */
  static Map<UUID, CompoundTag> players() throws Exception {
    var out = new LinkedHashMap<UUID, CompoundTag>();
    var given = new CompoundTag();
    for (var side : List.of("Left", "Right")) {
      var bird = MobCrossingOracle.place(MobCrossingOracle.natural(MobCrossingOracle.type("parrot")));
      given.put("ShoulderEntity" + side, MobCrossingOracle.save(bird));
    }
    for (int pass = 0; pass < 3; pass++) {
      var names = new TreeSet<String>(List.of("RootVehicle", "ender_pearls", "Dimension", "Pos"));
      player(new UUID(0, 9), given).load(SavedDataOracle.noting(TagValueInput.create(ProblemReporter.DISCARDING, server.registryAccess(), given), names));
      names.removeAll(PASSING);
      names.remove("UUID");
      for (var key : names) {
        if (given.contains(key)) continue;
        var text = SAMPLES.getOrDefault(key, MobCrossingOracle.SAMPLES.get(key));
        if (text == null) problems.add("no sample for the player's " + key);
        else given.put(key, TagParser.parseCompoundFully("{v:" + text + "}").get("v"));
      }
    }
    var fresh = save(player(new UUID(0, 9), new CompoundTag()));
    out.put(new UUID(1, 1), joined(new UUID(1, 1), given));
    for (var key : given.keySet())
      if (Objects.equals(fresh.get(key), out.get(new UUID(1, 1)).get(key)) && !RIDING.contains(key)) problems.add("the player's " + key + " leaves the save as it was: " + fresh.get(key));

    out.put(new UUID(1, 2), joined(new UUID(1, 2), new CompoundTag()));
    var boat = "{Pos:[8.5d,90.0d,8.5d],playerGameType:0,RootVehicle:{Attach:[I;6,6,6,%d],Entity:{id:\"minecraft:oak_boat\",UUID:[I;6,6,6,%d],Pos:[8.5d,89.0d,8.5d]%s}}}";
    out.put(new UUID(1, 3), joined(new UUID(1, 3), TagParser.parseCompoundFully(boat.formatted(1, 1, ""))));
    out.put(new UUID(1, 4), joined(new UUID(1, 4), TagParser.parseCompoundFully(boat.formatted(2, 2, ",Passengers:[{id:\"minecraft:cow\",UUID:[I;6,6,6,3],Pos:[8.5d,89.0d,8.5d]}]"))));
    out.put(new UUID(1, 5), joined(new UUID(1, 5), TagParser.parseCompoundFully("{Pos:[3.5d,64.5d,3.5d],Dimension:\"minecraft:the_end\",playerGameType:2,Motion:[0.1d,-0.2d,0.3d],sleeping_pos:[I;3,64,3],Health:0.0f,DeathTime:4s,active_effects:[{id:\"minecraft:health_boost\",amplifier:2b,duration:500},{id:\"minecraft:haste\",duration:-1}]}")));
    return out;
  }

  // ---- verify ----

  static void verify(Path factsPath, Path exported, Path bare) throws Exception {
    var facts = JsonParser.parseString(Files.readString(factsPath)).getAsJsonObject();
    var world = Path.of(facts.get("world").getAsString());
    server.submit(() -> {
      run("tick freeze");
      for (var level : server.getAllLevels()) for (int x = 0; x < 3; x++) for (int z = 0; z < 3; z++) level.getChunk(x, z);
    }).get();
    int files = 0;
    for (var export : List.of(exported, bare)) {
      var differences = new ArrayList<String>();
      var theirs = new TreeSet<String>();
      for (var file : dataFiles(world)) theirs.add(world.relativize(file).toString());
      for (var file : dataFiles(export))
        if (!theirs.remove(export.relativize(file).toString())) differences.add(export.relativize(file) + " is not vanilla's");
        else {
          files++;
          compare(file.getFileName().toString(), again(world, world.resolve(export.relativize(file))), again(export, file), differences);
        }
      // A file as in a new world need not be there.
      for (var file : theirs) {
        var type = type(world, world.resolve(file));
        if (!again(world, world.resolve(file)).equals(saved(type, type.constructor().get()))) differences.add(Path.of(file).getFileName() + ": missing");
      }
      compare("level.dat", level(world), level(export), differences);
      for (var element : facts.getAsJsonArray("players")) {
        var id = UUID.fromString(element.getAsString());
        var file = "players/data/" + id + ".dat";
        var tags = new ArrayList<CompoundTag>();
        for (var root : List.of(world, export)) {
          var tag = NbtIo.readCompressed(root.resolve(file), NbtAccounter.unlimitedHeap());
          tags.add(server.submit(() -> joined(id, tag)).get());
        }
        compare("player", tags.get(0), tags.get(1), differences);
        for (var name : List.of("players/stats/" + id + ".json", "players/advancements/" + id + ".json"))
          if (!JsonParser.parseString(Files.readString(world.resolve(name))).equals(JsonParser.parseString(Files.readString(export.resolve(name))))) differences.add(name + " differs");
      }
      if (export == bare) differences.removeIf(line -> KEPT.contains(line.substring(0, line.indexOf(':'))));
      if (!differences.isEmpty()) throw new AssertionError(export.getFileName() + ": " + differences.size() + " differences:\n" + String.join("\n", differences));
    }
    System.out.println("PASS: vanilla loads " + files / 2 + " files of world data and " + facts.getAsJsonArray("players").size() + " players ValiMC exports as it loads its own");
  }

  static void compare(String where, CompoundTag theirs, CompoundTag ours, List<String> differences) {
    var keys = new TreeSet<>(theirs.keySet());
    keys.addAll(ours.keySet());
    if (where.equals("player")) keys.removeAll(PASSING);
    if (where.equals("level.dat")) keys.remove("LastPlayed");
    // An export numbers the raids anew; the tick only says when vanilla saves them.
    if (where.equals("raids.dat")) keys.removeAll(Set.of("next_id", "tick"));
    for (var key : keys) {
      var a = theirs.get(key);
      var b = ours.get(key);
      if (Objects.equals(a, b)) continue;
      if (a instanceof CompoundTag from && b instanceof CompoundTag to) compare(where + "/" + key, from, to, differences);
      else differences.add(where + "/" + key + ":\n   vanilla " + shown(a) + "\n   valimc  " + shown(b));
    }
  }

  static String shown(Tag tag) {
    var text = String.valueOf(tag);
    return text.length() > 1500 ? text.substring(0, 1500) + "..." : text;
  }

  // ---- both ----

  static RegistryOps<Tag> ops() { return server.registryAccess().createSerializationContext(NbtOps.INSTANCE); }

  static int version() { return net.minecraft.SharedConstants.getCurrentVersion().dataVersion().version(); }

  static ServerPlayer player(UUID id, CompoundTag tag) {
    var level = tag.read("Dimension", Level.RESOURCE_KEY_CODEC).map(server::getLevel).orElse(server.overworld());
    var profile = new GameProfile(id, "P" + id.getLeastSignificantBits());
    var player = new ServerPlayer(server, level, profile, ClientInformation.createDefault());
    // To a connection never made, which keeps what it is sent.
    player.connection = new ServerGamePacketListenerImpl(server, new Connection(PacketFlow.SERVERBOUND), player, CommonListenerCookie.createInitial(profile, false));
    return player;
  }

  /** What vanilla saves of the player whose file is `tag` once it has joined (`PrepareSpawnTask`). */
  static CompoundTag joined(UUID id, CompoundTag tag) {
    var player = player(id, tag);
    var input = TagValueInput.create(ProblemReporter.DISCARDING, server.registryAccess(), tag);
    player.load(input);
    // An effect's modifiers are its attributes' own once it is given.
    for (var effect : player.getActiveEffects()) effect.getEffect().value().addAttributeModifiers(player.getAttributes(), effect.getAmplifier());
    player.loadAndSpawnEnderPearls(input);
    // A pearl finds its thrower among a level's players, of which this is none.
    for (var level : server.getAllLevels())
      for (var pearl : tag.getListOrEmpty("ender_pearls").compoundStream().toList())
        if (level.getEntity(pearl.read("UUID", UUIDUtil.CODEC).orElseThrow()) instanceof ThrownEnderpearl thrown) player.registerEnderPearl(thrown);
    player.loadAndSpawnParentVehicle(input);
    if (tag.contains("RootVehicle") && !player.isPassenger()) throw new AssertionError("not in its vehicle: " + tag.get("RootVehicle"));
    var saved = save(player);
    var vehicle = player.getRootVehicle();
    if (vehicle != player) { player.stopRiding(); vehicle.getSelfAndPassengers().toList().forEach(Entity::discard); }
    List.copyOf(player.getEnderPearls()).forEach(Entity::discard);
    return saved;
  }

  static CompoundTag save(ServerPlayer player) {
    var out = TagValueOutput.createWithContext(ProblemReporter.DISCARDING, server.registryAccess());
    player.saveWithoutId(out);
    var tag = out.buildResult();
    MobCrossingOracle.sort(tag);
    tag.getCompound("RootVehicle").flatMap(v -> v.getCompound("Entity")).ifPresent(MobCrossingOracle::sort);
    // Lists in the order of a hash.
    tag.getCompound("recipeBook").ifPresent(book -> List.of("recipes", "toBeDisplayed").forEach(key -> sorted(book, key)));
    sorted(tag, "Tags");
    // A bird is kept as it was saved: as vanilla has it once it is off again.
    for (var side : List.of("ShoulderEntityLeft", "ShoulderEntityRight"))
      tag.getCompound(side).ifPresent(bird -> tag.put(side, MobCrossingOracle.save(EntityType.loadEntityRecursive(
          TagValueInput.create(ProblemReporter.DISCARDING, server.registryAccess(), bird), server.overworld(), EntitySpawnReason.LOAD, e -> e))));
    return tag;
  }

  static void sorted(CompoundTag tag, String key) {
    var list = new ArrayList<>(tag.getListOrEmpty(key));
    list.sort(Comparator.comparing(Tag::toString));
    var out = new ListTag();
    out.addAll(list);
    if (tag.contains(key)) tag.put(key, out);
  }

  /** Every saved data file of a world. */
  static List<Path> dataFiles(Path world) throws Exception {
    var out = new ArrayList<Path>();
    for (var root : List.of("data", "dimensions"))
      try (var files = Files.walk(world.resolve(root))) { files.filter(f -> f.toString().endsWith(".dat")).sorted().forEach(out::add); }
    return out;
  }

  static SavedDataType<?> type(Path world, Path file) throws Exception {
    var name = file.getFileName().toString();
    if (name.equals("command_storage.dat")) {
      var type = Class.forName(CommandStorage.class.getName() + "$Container").getDeclaredMethod("type", String.class);
      type.setAccessible(true);
      return (SavedDataType<?>) type.invoke(null, file.getParent().getFileName().toString());
    }
    var parent = file.getParent().getFileName().toString();
    if (parent.equals("maps") && !name.equals("last_id.dat")) return MapItemSavedData.type(new MapId(Integer.parseInt(name.replace(".dat", ""))));
    for (var type : List.<SavedDataType<?>>of(RandomSequences.TYPE, Stopwatches.TYPE, Raids.TYPE, ScoreboardSaveData.TYPE, TicketStorage.TYPE,
        GameRuleMap.TYPE, WorldBorder.TYPE, TimerQueue.TYPE, WorldGenSettings.TYPE, WanderingTraderData.TYPE, WeatherData.TYPE, MapIndex.TYPE,
        EnderDragonFight.TYPE, ServerClockManager.TYPE, CustomBossEvents.TYPE))
      if (file.endsWith("minecraft/" + type.id().getPath() + ".dat")) return type;
    throw new AssertionError("a file of no known data: " + file);
  }

  /** The data of a file as vanilla saves it again once loaded. */
  static <T extends SavedData> CompoundTag again(Path world, Path file) throws Exception {
    @SuppressWarnings("unchecked") var type = (SavedDataType<T>) type(world, file);
    var root = server.getDataStorage().readTagFromDisk(file, type.dataFixType(), version());
    return server.submit(() -> {
      var value = type.codec().parse(ops(), root.get("data")).getOrThrow(error -> new AssertionError(file + ": " + error));
      // They run on between being read and saved.
      if (value instanceof Stopwatches) return root.getCompoundOrEmpty("data");
      if (value instanceof ServerClockManager clocks) clocks.init(server);
      if (value instanceof WorldBorder border) border.applyInitialSettings(0);
      return saved(type, value);
    }).get();
  }

  @SuppressWarnings("unchecked")
  static <T extends SavedData> CompoundTag saved(SavedDataType<T> type, Object value) {
    if (value instanceof ServerClockManager clocks && clocks.packState().clocks().isEmpty()) clocks.init(server);
    var tag = (CompoundTag) type.codec().encodeStart(ops(), (T) value).getOrThrow();
    for (var key : List.of("tickets", "banners", "frames")) sorted(tag, key);
    return tag;
  }

  static CompoundTag level(Path world) throws Exception {
    var data = NbtIo.readCompressed(world.resolve("level.dat"), NbtAccounter.unlimitedHeap()).getCompoundOrEmpty("Data");
    var input = new Dynamic<Tag>(NbtOps.INSTANCE, data);
    var settings = LevelSettings.parse(input, input.read(WorldDataConfiguration.MAP_CODEC.codec()).result().orElse(WorldDataConfiguration.DEFAULT));
    return PrimaryLevelData.parse(input, settings, PrimaryLevelData.SpecialWorldProperty.NONE, Lifecycle.stable()).createTag(null);
  }

  static void write(Path file, CompoundTag tag) throws Exception {
    Files.createDirectories(file.getParent());
    NbtIo.writeCompressed(tag, file);
  }

  static void write(Path world, String file, String text) throws Exception {
    Files.createDirectories(world.resolve(file).getParent());
    Files.writeString(world.resolve(file), text);
  }
}
