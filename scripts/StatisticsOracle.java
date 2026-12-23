import com.google.gson.*;
import com.mojang.authlib.GameProfile;
import com.mojang.datafixers.DataFixer;
import io.netty.buffer.Unpooled;
import java.nio.file.*;
import java.util.*;
import net.minecraft.SharedConstants;
import net.minecraft.core.*;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.network.RegistryFriendlyByteBuf;
import net.minecraft.network.chat.Component;
import net.minecraft.network.protocol.Packet;
import net.minecraft.network.protocol.game.*;
import net.minecraft.resources.Identifier;
import net.minecraft.server.*;
import net.minecraft.server.dedicated.DedicatedServer;
import net.minecraft.server.level.*;
import net.minecraft.server.network.ServerGamePacketListenerImpl;
import net.minecraft.stats.*;
import net.minecraft.util.datafix.DataFixers;
import net.minecraft.world.InteractionResult;
import net.minecraft.world.MenuProvider;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.entity.BlockEntity;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.gameevent.GameEvent;
import net.minecraft.world.level.material.FluidState;
import net.minecraft.world.level.material.Fluids;
import net.minecraft.world.phys.*;
import net.minecraft.world.scores.*;
import net.minecraft.world.scores.criteria.ObjectiveCriteria;

/**
 * Statistics parity (VMC-052a) on vanilla's own `ServerStatsCounter`,
 * `ServerPlayer.awardStat` and `ServerScoreboard`: random awards and resets
 * with the packets the statistics screen gets, the file they leave and the
 * scores of objectives that count them; how files are read, broken ones too;
 * and which statistic an empty hand's use of each block awards.
 *
 *     StatisticsOracle OUT
 */
public class StatisticsOracle {
  static RegistryAccess.Frozen REGISTRIES;
  static ServerScoreboard scoreboard;
  static Host server;
  static World level;
  static String sent;
  static final List<Stat<?>> awarded = new ArrayList<>();

  static class Host extends DedicatedServer {
    Host() { super(null, null, null, null, null, null, null, null, null, null); }
    @Override public ServerScoreboard getScoreboard() { return scoreboard; }
    @Override public DataFixer getFixerUpper() { return DataFixers.getDataFixer(); }
    @Override public net.minecraft.server.dedicated.DedicatedPlayerList getPlayerList() { return players; }
  }
  static class Nobody extends net.minecraft.server.dedicated.DedicatedPlayerList {
    Nobody() { super(null, null, null); }
    @Override public List<ServerPlayer> getPlayers() { return List.of(); }
    @Override public void broadcastAll(Packet<?> packet) {}
  }
  static Nobody players;

  static class World extends ServerLevel {
    BlockState state;
    BlockEntity entity;
    World() { super(null, null, null, null, null, null, false, 0L, List.of(), false); }
    @Override public MinecraftServer getServer() { return server; }
    @Override public ServerScoreboard getScoreboard() { return scoreboard; }
    @Override public BlockState getBlockState(BlockPos pos) { return pos.equals(BlockPos.ZERO) ? state : Blocks.AIR.defaultBlockState(); }
    @Override public FluidState getFluidState(BlockPos pos) { return Fluids.EMPTY.defaultFluidState(); }
    @Override public BlockEntity getBlockEntity(BlockPos pos) { return pos.equals(BlockPos.ZERO) ? entity : null; }
    @Override public boolean setBlock(BlockPos pos, BlockState next, int flags, int limit) { return true; }
    @Override public boolean setBlock(BlockPos pos, BlockState next, int flags) { return true; }
    @Override public void blockEvent(BlockPos pos, Block block, int a, int b) {}
    @Override public void gameEvent(Holder<GameEvent> event, Vec3 at, GameEvent.Context context) {}
    @Override public boolean noCollision(AABB box) { return true; }
    // A beacon reads it as it comes into its level.
    @Override public int getMinY() { return -64; }
    @Override public net.minecraft.util.RandomSource getRandom() { return net.minecraft.util.RandomSource.create(1); }
    @Override public <T extends net.minecraft.world.entity.Entity> List<T> getEntitiesOfClass(Class<T> type, AABB box, java.util.function.Predicate<? super T> test) { return List.of(); }
    @Override public void playSound(net.minecraft.world.entity.Entity except, double x, double y, double z, net.minecraft.sounds.SoundEvent sound, net.minecraft.sounds.SoundSource source, float volume, float pitch) {}
    @Override public void levelEvent(net.minecraft.world.entity.Entity except, int type, BlockPos pos, int data) {}
  }

  static class Wire extends ServerGamePacketListenerImpl {
    Wire() { super(null, null, null, null); }
    @Override public void send(Packet<?> packet) { sent = wire(packet); }
  }

  static class Player extends ServerPlayer {
    GameProfile profile;
    boolean records;
    Player() { super(null, null, null, null); }
    @Override public GameProfile getGameProfile() { return profile; }
    @Override public Component getName() { return Component.literal(profile.name()); }
    @Override public ServerLevel level() { return level; }
    @Override public boolean isSpectator() { return false; }
    @Override public boolean isCreative() { return false; }
    @Override public boolean canEat(boolean always) { return true; }
    @Override public OptionalInt openMenu(MenuProvider provider) { return OptionalInt.of(1); }
    @Override public void awardStat(Stat<?> stat, int count) {
      if (records) awarded.add(stat); else super.awardStat(stat, count);
    }
  }

  @SuppressWarnings({"rawtypes", "unchecked"})
  static String wire(Packet<?> packet) {
    var buffer = new RegistryFriendlyByteBuf(Unpooled.buffer(), REGISTRIES);
    GameProtocols.CLIENTBOUND_TEMPLATE.bind(b -> new RegistryFriendlyByteBuf(b, REGISTRIES)).codec().encode(buffer, (Packet) packet);
    var bytes = new byte[buffer.readableBytes()];
    buffer.readBytes(bytes);
    buffer.release();
    return HexFormat.of().formatHex(bytes);
  }

  static sun.misc.Unsafe unsafe;
  static Object raw(Class<?> type) throws Exception { return unsafe.allocateInstance(type); }
  static void put(Object of, Class<?> owner, String name, Object value) throws Exception {
    unsafe.putObject(of, unsafe.objectFieldOffset(owner.getDeclaredField(name)), value);
  }

  static Player player(ServerStatsCounter stats) throws Exception {
    var p = (Player) raw(Player.class);
    p.profile = new GameProfile(new UUID(0, 1), "Alice");
    put(p, net.minecraft.world.entity.player.Player.class, "gameProfile", p.profile);
    put(p, ServerPlayer.class, "stats", stats);
    p.connection = (Wire) raw(Wire.class);
    return p;
  }

  @SuppressWarnings({"rawtypes", "unchecked"})
  static JsonArray name(Stat<?> stat) {
    var row = new JsonArray();
    row.add(BuiltInRegistries.STAT_TYPE.getKey(stat.getType()).toString());
    row.add(((Registry) stat.getType().getRegistry()).getKey(stat.getValue()).toString());
    return row;
  }

  static List<Stat<?>> every() {
    var all = new ArrayList<Stat<?>>();
    for (var type : BuiltInRegistries.STAT_TYPE) all.addAll(every(type));
    return all;
  }
  static <T> List<Stat<?>> every(StatType<T> type) {
    var all = new ArrayList<Stat<?>>();
    for (T value : type.getRegistry()) all.add(type.get(value));
    return all;
  }

  static JsonObject sequence(long seed, List<Stat<?>> every, Path folder) throws Exception {
    var random = new Random(seed);
    scoreboard = new ServerScoreboard(server);
    var pool = new ArrayList<Stat<?>>();
    for (int i = 0; i < 40; i++) pool.add(every.get(random.nextInt(every.size())));
    pool.add(Stats.CUSTOM.get(Stats.JUMP));
    var objectives = new JsonArray();
    for (int i = 0; i < 6; i++) {
      var criterion = pool.get(random.nextInt(pool.size())).getName();
      scoreboard.addObjective("o" + i, ObjectiveCriteria.byName(criterion).orElseThrow(), Component.literal("o"), ObjectiveCriteria.RenderType.INTEGER, false, null);
      objectives.add(criterion);
    }
    var file = folder.resolve(seed + ".json");
    var p = player(new ServerStatsCounter(server, file));
    var ops = new JsonArray();
    for (int i = 0; i < 400; i++) {
      var op = new JsonArray();
      int kind = random.nextInt(60);
      if (kind == 0) {
        sent = null;
        p.getStats().sendStats(p);
        op.add("send");
        op.add(sent);
      } else if (kind == 1) {
        p.getStats().save();
        p = player(new ServerStatsCounter(server, file));
        p.getStats().markAllDirty();
        op.add("rejoin");
      } else {
        var stat = pool.get(random.nextInt(pool.size()));
        op.add(kind < 6 ? "reset" : "award");
        op.addAll(name(stat));
        if (kind < 6) p.resetStat(stat);
        else {
          int count = kind < 8 ? Integer.MAX_VALUE - random.nextInt(50) : kind < 10 ? 0 : random.nextInt(1000);
          p.awardStat(stat, count);
          op.add(count);
        }
      }
      ops.add(op);
    }
    p.getStats().save();
    var row = new JsonObject();
    row.add("objectives", objectives);
    row.add("ops", ops);
    row.addProperty("file", Files.readString(file));
    var scores = new JsonArray();
    for (int i = 0; i < 6; i++) {
      var score = scoreboard.getPlayerScoreInfo(ScoreHolder.fromGameProfile(p.profile), scoreboard.getObjective("o" + i));
      scores.add(score == null ? null : score.value());
    }
    row.add("scores", scores);
    return row;
  }

  static final String[] FILES = {
    "", "{", "[]", "{}", "{\"DataVersion\":VERSION}", "{\"stats\":{},\"DataVersion\":VERSION}", "{\"stats\":[],\"DataVersion\":VERSION}",
    "{\"stats\":{\"minecraft:custom\":{\"minecraft:jump\":7,\"minecraft:nope\":3,\"minecraft:drop\":2}},\"DataVersion\":VERSION}",
    "{\"stats\":{\"minecraft:nope\":{\"minecraft:jump\":7},\"minecraft:mined\":{\"minecraft:stone\":4}},\"DataVersion\":VERSION}",
    "{\"stats\":{\"custom\":{\"jump\":7,\"minecraft:drop\":\"2\"},\"mined\":{\"stone\":1.9,\"dirt\":3000000000,\"sand\":-5}},\"DataVersion\":VERSION}",
    "{\"stats\":{\"minecraft:used\":{\"minecraft:air\":1,\"minecraft:stone\":true,\"minecraft:stick\":null}},\"DataVersion\":VERSION}",
    "{\"stats\":{\"minecraft:killed\":{\"minecraft:zombie\":2147483647,\"minecraft:pig\":1e2}},\"DataVersion\":VERSION,\"other\":1}",
    "{\"stats\":{\"minecraft:killed\":7,\"minecraft:killed_by\":{\"minecraft:pig\":1}},\"DataVersion\":VERSION}",
    "{\"stats\":{\"minecraft:custom\":{\"minecraft:jump\":7}},\"DataVersion\":VERSION} x",
    "{'stats':{'minecraft:custom':{'minecraft:jump':7}},'DataVersion':VERSION}",
  };

  static JsonArray opened() throws Exception {
    var rows = new JsonArray();
    var p = player(null);
    p.records = true;
    put(p, net.minecraft.world.entity.player.Player.class, "enderChestInventory", new net.minecraft.world.inventory.PlayerEnderChestContainer());
    put(p, net.minecraft.world.entity.player.Player.class, "abilities", new net.minecraft.world.entity.player.Abilities());
    int failed = 0;
    for (var block : BuiltInRegistries.BLOCK) {
      level.state = block.defaultBlockState();
      if (block instanceof LecternBlock) level.state = level.state.setValue(LecternBlock.HAS_BOOK, true);
      level.entity = block instanceof EntityBlock e ? e.newBlockEntity(BlockPos.ZERO, level.state) : null;
      awarded.clear();
      String failure = null;
      try {
        if (level.entity != null) level.entity.setLevel(level);
        level.state.useWithoutItem(level, p, new BlockHitResult(new Vec3(.5, .5, 0), Direction.NORTH, BlockPos.ZERO, false));
      } catch (Throwable t) {
        failure = t.toString();
      }
      if (awarded.isEmpty() && failure != null) {
        failed++;
        if (System.getenv("STATISTICS_FAILURES") != null) System.err.println(block + ": " + failure);
      }
      for (var stat : awarded) {
        var row = new JsonArray();
        row.add(BuiltInRegistries.BLOCK.getKey(block).toString());
        row.addAll(name(stat));
        rows.add(row);
      }
    }
    System.err.println(failed + " blocks' uses needed a real level before any award");
    return rows;
  }

  public static void main(String[] args) throws Exception {
    SharedConstants.tryDetectVersion();
    Bootstrap.bootStrap();
    var lookup = net.minecraft.data.registries.VanillaRegistries.createWorldLookup();
    BuiltInRegistries.DATA_COMPONENT_INITIALIZERS.build(lookup).forEach(p -> p.apply());
    REGISTRIES = RegistryAccess.fromRegistryOfRegistries(BuiltInRegistries.REGISTRY);
    var u = sun.misc.Unsafe.class.getDeclaredField("theUnsafe");
    u.setAccessible(true);
    unsafe = (sun.misc.Unsafe) u.get(null);
    server = (Host) raw(Host.class);
    players = (Nobody) raw(Nobody.class);
    level = (World) raw(World.class);
    var folder = Files.createTempDirectory("statistics");
    var every = every();
    var sequences = new JsonArray();
    for (long seed = 1; seed <= 60; seed++) sequences.add(sequence(seed, every, folder));
    var files = new JsonArray();
    var version = Integer.toString(SharedConstants.getCurrentVersion().dataVersion().version());
    for (int i = 0; i < FILES.length; i++) {
      var file = folder.resolve("file" + i + ".json");
      var text = FILES[i].replace("VERSION", version);
      Files.writeString(file, text);
      var stats = new ServerStatsCounter(server, file);
      stats.save();
      var row = new JsonObject();
      row.addProperty("text", text);
      row.addProperty("read", Files.readString(file));
      files.add(row);
    }
    var types = new JsonObject();
    for (var type : BuiltInRegistries.STAT_TYPE) types.addProperty(BuiltInRegistries.STAT_TYPE.getKey(type).toString(), BuiltInRegistries.STAT_TYPE.getId(type));
    var out = new JsonObject();
    out.add("types", types);
    out.add("sequences", sequences);
    out.add("files", files);
    out.add("opened", opened());
    Files.writeString(Path.of(args[0]), new Gson().toJson(out));
    System.out.println("PASS: " + sequences.size() + " sequences, " + files.size() + " files and " + out.getAsJsonArray("opened").size() + " blocks on vanilla's statistics.");
  }
}
