import com.google.gson.*;
import com.mojang.authlib.GameProfile;
import com.mojang.brigadier.CommandDispatcher;
import com.mojang.brigadier.exceptions.CommandSyntaxException;
import com.mojang.serialization.Lifecycle;
import io.netty.buffer.Unpooled;
import java.nio.file.*;
import java.util.*;
import java.util.function.Predicate;
import net.minecraft.SharedConstants;
import net.minecraft.commands.*;
import net.minecraft.core.*;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.core.registries.Registries;
import net.minecraft.data.registries.VanillaRegistries;
import net.minecraft.data.worldgen.BootstrapContext;
import net.minecraft.nbt.*;
import net.minecraft.network.*;
import net.minecraft.network.chat.*;
import net.minecraft.network.protocol.Packet;
import net.minecraft.network.protocol.game.*;
import net.minecraft.resources.ResourceKey;
import net.minecraft.server.Bootstrap;
import net.minecraft.server.MinecraftServer;
import net.minecraft.server.ServerScoreboard;
import net.minecraft.server.commands.*;
import net.minecraft.server.dedicated.DedicatedServer;
import net.minecraft.server.level.ServerLevel;
import net.minecraft.server.level.ServerPlayer;
import net.minecraft.server.network.ServerGamePacketListenerImpl;
import net.minecraft.server.permissions.LevelBasedPermissionSet;
import net.minecraft.server.players.PlayerList;
import net.minecraft.world.entity.Entity;
import net.minecraft.world.entity.EntityType;
import net.minecraft.world.entity.EntityTypes;
import net.minecraft.world.flag.FeatureFlags;
import net.minecraft.world.level.GameType;
import net.minecraft.world.level.entity.EntityTypeTest;
import net.minecraft.world.phys.*;
import net.minecraft.world.scores.*;
import net.minecraft.world.scores.criteria.ObjectiveCriteria;

/**
 * Scoreboard parity (VMC-052b): sequences of `/scoreboard`, `/team`,
 * `/teammsg`, `/trigger`, `/execute` and `/tellraw` inputs, and scripted
 * score changes from play (`#`), on vanilla's own `ServerScoreboard` with two
 * players online. Per input: the feedback as system chat packets (failures
 * red) with its broadcast flag, the result, the packets broadcast to
 * players, what each player is sent in chat; after each sequence the packets
 * of a joining player and the saved data.
 *
 *     ScoreboardOracle OUT
 */
public class ScoreboardOracle {
  static final HexFormat HEX = HexFormat.of();
  static final List<String> events = new ArrayList<>();
  static final List<JsonObject> chats = new ArrayList<>();
  static RegistryAccess.Frozen REGISTRIES;
  static ServerScoreboard scoreboard;
  static Server server;
  static World level;
  static Online online;
  static List<ServerPlayer> players = new ArrayList<>();

  static class Server extends DedicatedServer {
    Server() { super(null, null, null, null, null, null, null, null, null, null); }
    @Override public ServerScoreboard getScoreboard() { return scoreboard; }
    @Override public Online getPlayerList() { return online; }
    @Override public Iterable<ServerLevel> getAllLevels() { return List.of(level); }
    @Override public RegistryAccess.Frozen registryAccess() { return REGISTRIES; }
    @Override public net.minecraft.server.ReloadableServerRegistries.Holder reloadableRegistries() { return new net.minecraft.server.ReloadableServerRegistries.Holder(REGISTRIES); }
    @Override public ChatDecorator getChatDecorator() { return ChatDecorator.PLAIN; }
    @Override public void logChatMessage(Component message, ChatType.Bound type, String tag) {}
  }

  static class Online extends net.minecraft.server.dedicated.DedicatedPlayerList {
    Online() { super(null, null, null); }
    @Override public List<ServerPlayer> getPlayers() { return players; }
    @Override public void broadcastAll(Packet<?> packet) { events.add(wire(packet)); }
    @Override public ServerPlayer getPlayerByName(String name) {
      for (var p : players) if (p.getGameProfile().name().equalsIgnoreCase(name)) return p;
      return null;
    }
    @Override public void updateEntireScoreboard(ServerScoreboard board, ServerPlayer player) { super.updateEntireScoreboard(board, player); }
  }

  static class World extends ServerLevel {
    World() { super(null, null, null, null, null, null, List.of(), false); }
    @Override public MinecraftServer getServer() { return server; }
    @Override public ServerScoreboard getScoreboard() { return scoreboard; }
    @Override public net.minecraft.server.waypoints.ServerWaypointManager getWaypointManager() { return new net.minecraft.server.waypoints.ServerWaypointManager(); }
    @Override public Entity getEntity(UUID id) {
      for (var p : players) if (p.getUUID().equals(id)) return p;
      return null;
    }
    @Override public List<ServerPlayer> players() { return players; }
    @Override public net.minecraft.world.flag.FeatureFlagSet enabledFeatures() { return FeatureFlags.DEFAULT_FLAGS; }
    @SuppressWarnings("unchecked")
    @Override public <T extends Entity> void getEntities(EntityTypeTest<Entity, T> type, Predicate<? super T> selector, List<? super T> result, int max) {
      for (var p : players) {
        var t = type.tryCast(p);
        if (t != null && selector.test(t) && result.size() < max) result.add(t);
      }
    }
  }

  /** The first player's connection: what is sent to every player one by one. */
  static class Wire extends ServerGamePacketListenerImpl {
    boolean records;
    Wire() { super(null, null, null, null); }
    @Override public void send(Packet<?> packet) {
      if (!records) return;
      if (packet instanceof ClientboundSystemChatPacket) return;
      events.add(wire(packet));
    }
  }

  static class Player extends ServerPlayer {
    GameProfile profile;
    Player() { super(null, null, null, null); }
    @Override public GameProfile getGameProfile() { return profile; }
    @Override public UUID getUUID() { return profile.id(); }
    @Override public String getStringUUID() { return profile.id().toString(); }
    @Override public Component getName() { return Component.literal(profile.name()); }
    @Override public ServerLevel level() { return level; }
    @Override public EntityType<?> getType() { return EntityTypes.PLAYER; }
    @Override public boolean isAlive() { return true; }
    @Override public boolean isSpectator() { return false; }
    @Override public Vec3 position() { return new Vec3(10.5, 64, -3.25); }
    @Override public int getId() { return profile.name().equals("Alice") ? 1 : 2; }
    @Override public void sendSystemMessage(Component message, boolean overlay) {
      var c = new JsonObject();
      c.addProperty("to", profile.name());
      c.addProperty("packet", wire(new ClientboundSystemChatPacket(message, overlay)));
      chats.add(c);
    }
    @Override public void sendSystemMessage(Component message) { sendSystemMessage(message, false); }
    @Override public void sendChatMessage(OutgoingChatMessage message, boolean filtered, ChatType.Bound type) {
      var c = new JsonObject();
      c.addProperty("to", profile.name());
      c.addProperty("type", type.chatType().unwrapKey().orElseThrow().identifier().toString());
      c.addProperty("name", component(type.name()));
      c.addProperty("target", type.targetName().map(ScoreboardOracle::component).orElse(null));
      c.addProperty("content", component(message.content()));
      chats.add(c);
    }
  }

  @SuppressWarnings({"rawtypes", "unchecked"})
  static String wire(Packet<?> packet) {
    var buffer = new RegistryFriendlyByteBuf(Unpooled.buffer(), REGISTRIES);
    try {
      GameProtocols.CLIENTBOUND_TEMPLATE.bind(b -> new RegistryFriendlyByteBuf(b, REGISTRIES)).codec().encode(buffer, (Packet) packet);
      var bytes = new byte[buffer.readableBytes()];
      buffer.readBytes(bytes);
      return HEX.formatHex(bytes);
    } finally {
      buffer.release();
    }
  }

  static String component(Component c) {
    var buffer = new RegistryFriendlyByteBuf(Unpooled.buffer(), REGISTRIES);
    ComponentSerialization.TRUSTED_STREAM_CODEC.encode(buffer, c);
    var bytes = new byte[buffer.readableBytes()];
    buffer.readBytes(bytes);
    buffer.release();
    return HEX.formatHex(bytes);
  }

  /** What a source shows. Asking whether to inform admins precedes a message that broadcasts. */
  static CommandSourceStack source(ServerPlayer player, List<JsonObject> messages) {
    var sink = new CommandSource() {
      boolean broadcast;
      public void sendSystemMessage(Component message) {
        var m = new JsonObject();
        m.addProperty("packet", wire(new ClientboundSystemChatPacket(message, false)));
        m.addProperty("broadcast", broadcast);
        broadcast = false;
        messages.add(m);
      }
      public boolean acceptsSuccess() { return true; }
      public boolean acceptsFailure() { return true; }
      public boolean shouldInformAdmins() {
        broadcast = true;
        return false;
      }
    };
    var at = new Vec3(10.5, 64, -3.25);
    return player == null
      ? new CommandSourceStack(sink, at, Vec2.ZERO, level, LevelBasedPermissionSet.OWNER, Component.literal("Server"), server)
      : new CommandSourceStack(sink, at, Vec2.ZERO, level, LevelBasedPermissionSet.OWNER, server, player);
  }

  static final String[][] SEQUENCES = {
    // Objectives: every option, unchanged ones, errors.
    {"scoreboard objectives list", "scoreboard objectives add a dummy", "scoreboard objectives add a dummy",
     "scoreboard objectives add b minecraft.mined:minecraft.stone {text:\"B\",color:\"gold\"}", "scoreboard objectives add c health",
     "scoreboard objectives add t mined:stone \"T\"", "scoreboard objectives add s dummy [\"x\",{score:{name:\"Alice\",objective:\"a\"}}]",
     "scoreboard objectives list", "scoreboard objectives setdisplay sidebar", "scoreboard objectives setdisplay sidebar a",
     "scoreboard objectives setdisplay sidebar a", "scoreboard objectives setdisplay list a", "scoreboard objectives setdisplay sidebar b",
     "scoreboard objectives setdisplay list b", "scoreboard objectives setdisplay below_name c", "scoreboard objectives setdisplay sidebar.team.red c",
     "scoreboard objectives setdisplay sidebar nope", "scoreboard objectives setdisplay sidebar",
     "scoreboard objectives modify b displayname {text:\"B\",color:\"gold\"}", "scoreboard objectives modify b displayname \"BB\"",
     "scoreboard objectives modify a displayname \"AA\"",
     "scoreboard objectives modify b rendertype hearts", "scoreboard objectives modify b rendertype hearts", "scoreboard objectives modify b rendertype integer",
     "scoreboard objectives modify b displayautoupdate true", "scoreboard objectives modify b displayautoupdate true",
     "scoreboard objectives modify b displayautoupdate false", "scoreboard objectives modify b numberformat",
     "scoreboard objectives modify b numberformat blank", "scoreboard objectives modify b numberformat fixed {text:\"f\",bold:true}",
     "scoreboard objectives modify b numberformat styled {color:\"red\",bold:true}", "scoreboard objectives modify nope numberformat",
     "scoreboard objectives remove c", "scoreboard objectives remove b", "scoreboard objectives remove b", "scoreboard objectives remove a"},
    // Scores, wildcards, wrapping, readers' errors.
    {"scoreboard players list", "scoreboard players set * a 1", "scoreboard objectives add a dummy", "scoreboard players set * a 1",
     "scoreboard objectives add hp health", "scoreboard players set Alice hp 3", "scoreboard players get Alice a",
     "scoreboard objectives setdisplay sidebar a", "scoreboard players set alice a 5", "scoreboard players get ALICE a",
     "scoreboard players set #fake a 0", "scoreboard players set #fake a 0", "scoreboard players get #fake a", "scoreboard players get * a",
     "scoreboard players set @a a 7", "scoreboard players set @a a 0", "scoreboard players add @a a 0", "scoreboard players add @a a 2147483647",
     "scoreboard players add Alice a 1", "scoreboard players remove Alice a 1", "scoreboard players remove @a a 5",
     "scoreboard players add * a 1", "scoreboard players list", "scoreboard players list Alice", "scoreboard players list nobody",
     "scoreboard players set @a[name=Carol] a 1", "scoreboard players get @s a", "scoreboard players set 00000000-0000-0000-0000-000000000001 a 9",
     "scoreboard players set 0-0-0-0-9 a 9", "scoreboard players list 0-0-0-0-9", "scoreboard players reset 0-0-0-0-9",
     "scoreboard objectives add b dummy", "scoreboard players set @a b 4", "scoreboard players list Bob", "scoreboard players reset Bob a",
     "scoreboard players reset Bob a", "scoreboard players reset Bob b", "scoreboard players reset nobody b", "scoreboard players reset @a",
     "scoreboard players list", "scoreboard players reset *", "scoreboard players reset *"},
    // Operations.
    {"scoreboard objectives add a dummy", "scoreboard objectives add b dummy", "scoreboard objectives add r level",
     "scoreboard objectives setdisplay sidebar a", "scoreboard objectives setdisplay list b",
     "scoreboard players set x a 7", "scoreboard players set y b 3", "scoreboard players operation x a += y b", "scoreboard players operation x a -= y b",
     "scoreboard players operation x a *= y b", "scoreboard players operation x a /= y b", "scoreboard players operation x a %= y b",
     "scoreboard players set x a -7", "scoreboard players operation x a /= y b", "scoreboard players set x a -7", "scoreboard players operation x a %= y b",
     "scoreboard players set y b -3", "scoreboard players set x a 7", "scoreboard players operation x a %= y b", "scoreboard players operation x a < y b",
     "scoreboard players operation x a > y b", "scoreboard players set y b 11", "scoreboard players operation x a > y b", "scoreboard players set y b 2",
     "scoreboard players operation x a >< y b", "scoreboard players operation x a = y b", "scoreboard players operation x a = z b",
     "scoreboard players operation x a /= z b", "scoreboard players operation x a %= z b", "scoreboard players operation x r = y b",
     "scoreboard players operation x a = y r", "scoreboard players operation @a a = y b", "scoreboard players operation x a += @a a",
     "scoreboard players operation @a a >< x a", "scoreboard players operation x a >< x a", "scoreboard players set x a -2147483648",
     "scoreboard players set y b -1", "scoreboard players operation x a /= y b", "scoreboard players operation x a *= x a",
     "scoreboard players operation x nope = y b", "scoreboard players operation x a = y nope"},
    // Triggers, on the player that runs them.
    {"scoreboard objectives add go trigger", "scoreboard objectives add a dummy", "trigger go", "scoreboard players enable @s a",
     "scoreboard players enable @s go", "scoreboard players enable @s go", "trigger go", "trigger go", "scoreboard players get @s go",
     "scoreboard objectives setdisplay sidebar go", "scoreboard players enable @a go", "trigger go add 5", "scoreboard players enable @a go",
     "trigger go set -3", "trigger go set 1", "trigger a", "trigger nope", "scoreboard players enable new go", "@Server trigger go"},
    // Display names and number formats of single scores.
    {"scoreboard objectives add a dummy", "scoreboard objectives setdisplay list a", "scoreboard players display name x a \"X\"",
     "scoreboard players display name x a \"X\"", "scoreboard players display name x a", "scoreboard players display name @a a {text:\"p\",color:\"red\"}",
     "scoreboard players display numberformat x a blank", "scoreboard players display numberformat x a blank",
     "scoreboard players display numberformat @a a fixed [\"1\",\"2\"]", "scoreboard players display numberformat x a styled {italic:true,color:\"#12ab34\"}",
     "scoreboard players display numberformat x a", "scoreboard players display numberformat x nope blank",
     "scoreboard objectives modify a displayautoupdate true", "scoreboard players set @a a 3", "scoreboard players set x a 3",
     "team add red", "team modify red color red", "team modify red prefix \"[R] \"", "team join red Alice", "scoreboard players set @a a 3",
     "scoreboard players add @a a 0", "tellraw @a {score:{name:\"x\",objective:\"a\"}}",
     "tellraw @a {score:{name:\"*\",objective:\"a\"},color:\"blue\"}", "scoreboard players display numberformat x a styled {italic:true,color:\"#12ab34\"}",
     "tellraw @a {score:{name:\"x\",objective:\"a\"},color:\"blue\"}", "scoreboard objectives modify a numberformat fixed {text:\"F\",extra:[\"G\"]}",
     "tellraw @a [{score:{name:\"@s\",objective:\"a\"}},{score:{name:\"Bob\",objective:\"a\"}},{score:{name:\"none\",objective:\"a\"}},{score:{name:\"x\",objective:\"no\"}}]",
     "tellraw @a {score:{name:\"@a\",objective:\"a\"}}", "tellraw @a {selector:\"@a\"}"},
    // Teams: every option.
    {"team list", "team add red", "team add red", "team add blue {text:\"Blue\",color:\"blue\"}", "team list", "team list red", "team join red",
     "team join red @a", "team list red", "team join blue Bob", "team join blue #x", "team join blue Bob", "team list blue", "team join nope Bob",
     "team join red @a[name=Carol]", "team leave nobody", "team leave Bob", "team leave Bob", "team leave @a", "@Server team join red",
     "team empty red", "team join red @a", "team empty red", "team empty red", "team modify red displayName \"red\"", "team modify red displayName \"Red\"",
     "team modify red color reset", "team modify red color red", "team modify red color red", "team modify red color dark_blue", "team modify red color reset",
     "team modify red color white", "team modify red friendlyFire true", "team modify red friendlyFire false", "team modify red friendlyFire false",
     "team modify red friendlyFire true", "team modify red seeFriendlyInvisibles true", "team modify red seeFriendlyInvisibles false",
     "team modify red seeFriendlyInvisibles false", "team modify red nametagVisibility always", "team modify red nametagVisibility never",
     "team modify red nametagVisibility hideForOtherTeams", "team modify red nametagVisibility hideForOwnTeam",
     "team modify red deathMessageVisibility always", "team modify red deathMessageVisibility never",
     "team modify red deathMessageVisibility hideForOtherTeams", "team modify red deathMessageVisibility hideForOwnTeam",
     "team modify red collisionRule always", "team modify red collisionRule never", "team modify red collisionRule pushOtherTeams",
     "team modify red collisionRule pushOwnTeam", "team modify red prefix {text:\"<\",color:\"gold\"}", "team modify red suffix [\">\",{text:\"!\",bold:true}]",
     "team join red Alice", "scoreboard objectives add a dummy", "scoreboard players set @a a 2", "scoreboard players list Alice",
     "team remove red", "team remove red", "team list"},
    // Team chat.
    {"teammsg hello", "team add red \"R\"", "team join red Alice", "teammsg hello", "tm hi @a", "team join red Bob", "team modify red color green",
     "teammsg both", "team leave Alice", "teammsg gone", "@Server teammsg x"},
    // Conditions, stores and selectors.
    {"scoreboard objectives add a dummy", "scoreboard objectives add b dummy", "scoreboard objectives setdisplay sidebar b",
     "execute if score Alice a matches 0", "scoreboard players set Alice a 5", "scoreboard players set Bob a 7", "execute if score Alice a matches 5",
     "execute if score Alice a matches 6..", "execute unless score Alice a matches 6..", "execute if score Alice a < Bob a",
     "execute if score Alice a > Bob a", "execute if score Alice a <= Alice a", "execute if score Alice a >= Bob a", "execute if score Alice a = Alice a",
     "execute unless score Alice a = none a", "execute if score none a = none a", "execute if score Alice nope = Bob a", "execute if score * a = Bob a",
     "execute if score Alice a matches 5 run scoreboard players add Alice b 1", "execute unless score Alice a matches 5 run scoreboard players add Alice b 1",
     "execute store result score Alice b run scoreboard players get Bob a", "execute store success score Alice b run scoreboard players get Bob a",
     "execute store result score @a b run scoreboard players get none a", "execute store success score x b if score Alice a matches 5",
     "execute store success score x b if score Alice a matches 6", "execute store result score x b store success score y b run scoreboard players get Alice a",
     "execute store result score * b run scoreboard players set z a 9", "execute store result score x nope run scoreboard players get Alice a",
     "execute as @a run scoreboard players add @s b 10", "execute as @a store result score @s b run scoreboard players get @s a",
     "execute as @a if score @s a matches 7 run scoreboard players set @s b 77", "execute as @a run scoreboard players get @s nope",
     "scoreboard players set @a[scores={a=5}] b 1", "scoreboard players set @a[scores={a=5..,b=..2}] b 2", "scoreboard players set @a[scores={nope=1}] b 3",
     "team add red", "team join red Bob", "scoreboard players set @a[team=red] b 4", "scoreboard players set @a[team=!red] b 5",
     "scoreboard players set @a[team=] b 6", "scoreboard players set @a[team=!] b 8", "scoreboard players set @e[team=red] b 9"},
    // Play: criteria, read-only ones too, and entities that are gone.
    {"scoreboard objectives add k totalKillCount", "scoreboard objectives add k2 totalKillCount", "scoreboard objectives add hp health",
     "scoreboard objectives add tk teamkill.red", "scoreboard objectives setdisplay sidebar k", "scoreboard objectives setdisplay list hp",
     "#add totalKillCount Alice 1", "#add totalKillCount Alice 3", "#set health Alice 20", "#set health Alice 20", "#set health Alice 0",
     "#set health Bob 0", "#add teamkill.red Bob 1", "#add deathCount Bob 1", "scoreboard players list Alice", "scoreboard players list Bob",
     "team add red", "team join red 00000000-0000-0000-0000-0000000000aa", "scoreboard players set 00000000-0000-0000-0000-0000000000aa k 5",
     "#removed 00000000-0000-0000-0000-0000000000aa", "#removed 00000000-0000-0000-0000-0000000000ab", "team list red"},
  };

  static ObjectiveCriteria criterion(String name) { return ObjectiveCriteria.byName(name).orElseThrow(); }

  static void play(String line) {
    var w = line.substring(1).split(" ");
    switch (w[0]) {
      case "add" -> scoreboard.forAllObjectives(criterion(w[1]), online.getPlayerByName(w[2]), s -> s.add(Integer.parseInt(w[3])));
      case "set" -> scoreboard.forAllObjectives(criterion(w[1]), online.getPlayerByName(w[2]), s -> s.set(Integer.parseInt(w[3])));
      case "removed" -> {
        scoreboard.resetAllPlayerScores(ScoreHolder.forNameOnly(w[1]));
        scoreboard.removePlayerFromTeam(w[1]);
      }
      default -> throw new AssertionError(line);
    }
  }

  /** The built-in registries and the chat types `/teammsg` binds. */
  static RegistryAccess.Frozen registries() {
    var types = new MappedRegistry<ChatType>(Registries.CHAT_TYPE, Lifecycle.stable());
    ChatType.bootstrap(new BootstrapContext<ChatType>() {
      public Holder.Reference<ChatType> register(ResourceKey<ChatType> key, ChatType value) {
        return types.register(key, value, RegistrationInfo.BUILT_IN);
      }
      public <S> HolderGetter<S> lookup(ResourceKey<? extends Registry<? extends S>> key) { throw new AssertionError(key); }
      public <S> java.util.stream.Stream<Holder.Reference<S>> listContextElements(ResourceKey<? extends Registry<? extends S>> key) { throw new AssertionError(key); }
    });
    var all = new ArrayList<Registry<?>>();
    BuiltInRegistries.REGISTRY.forEach(all::add);
    all.add(types.freeze());
    return new RegistryAccess.ImmutableRegistryAccess(all).freeze();
  }

  static sun.misc.Unsafe unsafe;
  static Object raw(Class<?> type) throws Exception { return unsafe.allocateInstance(type); }

  static ServerPlayer player(String name, long id) throws Exception {
    var p = (Player) raw(Player.class);
    p.profile = new GameProfile(new UUID(0, id), name);
    var profile = net.minecraft.world.entity.player.Player.class.getDeclaredField("gameProfile");
    unsafe.putObject(p, unsafe.objectFieldOffset(profile), p.profile);
    var c = (Wire) raw(Wire.class);
    c.records = name.equals("Alice");
    p.connection = c;
    return p;
  }

  public static void main(String[] args) throws Exception {
    SharedConstants.tryDetectVersion();
    Bootstrap.bootStrap();
    REGISTRIES = registries();
    var u = sun.misc.Unsafe.class.getDeclaredField("theUnsafe");
    u.setAccessible(true);
    unsafe = (sun.misc.Unsafe) u.get(null);
    server = (Server) raw(Server.class);
    level = (World) raw(World.class);
    online = (Online) raw(Online.class);
    var lookup = VanillaRegistries.createWorldLookup();
    var dispatcher = new CommandDispatcher<CommandSourceStack>();
    ScoreboardCommand.register(dispatcher);
    TeamCommand.register(dispatcher);
    TeamMsgCommand.register(dispatcher);
    TriggerCommand.register(dispatcher);
    TellRawCommand.register(dispatcher);
    ExecuteCommand.register(dispatcher);
    dispatcher.setConsumer(ExecutionCommandSource.resultConsumer());
    var all = new JsonArray();
    int inputs = 0;
    for (var sequence : SEQUENCES) {
      scoreboard = new ServerScoreboard(server);
      players.clear();
      players.add(player("Alice", 1));
      players.add(player("Bob", 2));
      var rows = new JsonArray();
      for (var input : sequence) {
        var row = new JsonObject();
        row.addProperty("input", input);
        events.clear();
        chats.clear();
        var messages = new ArrayList<JsonObject>();
        if (input.startsWith("#")) {
          play(input);
        } else {
          boolean console = input.startsWith("@Server ");
          var command = console ? input.substring(8) : input;
          var source = source(console ? null : players.get(0), messages);
          try {
            row.addProperty("result", CommandTreeOracle.execute(dispatcher, lookup, command, source));
          } catch (CommandSyntaxException e) {
            if (e.getCursor() >= 0) throw new AssertionError("parse failure: " + input + ": " + e.getMessage());
            source.sendFailure(ComponentUtils.fromMessage(e.getRawMessage()));
          }
        }
        row.add("messages", new Gson().toJsonTree(messages));
        row.add("events", new Gson().toJsonTree(events));
        row.add("chats", new Gson().toJsonTree(chats));
        rows.add(row);
        inputs++;
      }
      var s = new JsonObject();
      s.add("rows", rows);
      events.clear();
      online.updateEntireScoreboard(scoreboard, players.get(0));
      s.add("join", new Gson().toJsonTree(events));
      s.addProperty("saved", saved());
      all.add(s);
    }
    Files.writeString(Path.of(args[0]), new Gson().toJson(all));
    System.out.println("PASS: " + SEQUENCES.length + " sequences / " + inputs + " inputs on vanilla's scoreboard.");
  }

  static String saved() throws Exception {
    var data = new ScoreboardSaveData(ScoreboardSaveData.Packed.EMPTY);
    var dirty = ServerScoreboard.class.getDeclaredField("dirty");
    dirty.setAccessible(true);
    dirty.set(scoreboard, true);
    scoreboard.storeToSaveDataIfDirty(data);
    var tag = ScoreboardSaveData.Packed.CODEC.encodeStart(REGISTRIES.createSerializationContext(NbtOps.INSTANCE), data.getData()).getOrThrow();
    var bytes = new java.io.ByteArrayOutputStream();
    NbtIo.writeUnnamedTagWithFallback(tag, new java.io.DataOutputStream(bytes));
    return HEX.formatHex(bytes.toByteArray());
  }
}
