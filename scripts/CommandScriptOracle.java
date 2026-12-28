import com.google.gson.*;
import com.mojang.authlib.services.MinecraftServicesDiscoveryService;
import com.mojang.serialization.JsonOps;
import java.lang.reflect.*;
import java.net.Proxy;
import java.net.ServerSocket;
import java.nio.file.*;
import java.util.*;
import java.util.concurrent.TimeUnit;
import net.minecraft.SharedConstants;
import net.minecraft.commands.*;
import net.minecraft.core.registries.Registries;
import net.minecraft.network.chat.*;
import net.minecraft.server.*;
import net.minecraft.server.dedicated.*;
import net.minecraft.server.notifications.NotificationManager;
import net.minecraft.server.packs.repository.*;
import net.minecraft.server.permissions.LevelBasedPermissionSet;
import net.minecraft.util.Util;
import net.minecraft.util.datafix.DataFixers;
import net.minecraft.world.level.dimension.LevelStem;
import net.minecraft.world.level.storage.LevelStorageSource;
import net.minecraft.world.phys.*;

/**
 * Command parity on a real world (VMC-053q): runs the command scripts of
 * `scripts/command_scripts/*.txt` on a dedicated server of the pinned jar, in a
 * flat world whose ticks are frozen, and writes for every command its result
 * and the messages its source is sent.
 *
 *     CommandScriptOracle DIR OUT
 *
 * A script is one command per line; `#` lines are comments, and `@step N` lets
 * the game run N ticks. After `@hold` the chunks here are forced again after each
 * tick, since a run of tests lets go of all there are (VMC-053r7). `@press BUTTON X Y Z` presses save, load or detect of the
 * structure block there, and `@file NAME` gives the structure file NAME as SNBT
 * (VMC-054c). All of them run one after another from the server's own
 * source at (8.5, 100, 8.5), whose chunks stay loaded. The world has the data
 * packs of `scripts/command_scripts/packs`.
 */
public class CommandScriptOracle {
  static final Path SCRIPTS = Path.of("scripts/command_scripts");

  public static void main(String[] args) throws Exception {
    // The server's own threads outlive it.
    try {
      run(Path.of(args[0]), Path.of(args[1]));
    } catch (Throwable error) {
      error.printStackTrace();
      Runtime.getRuntime().halt(1);
    }
    System.out.flush();
    Runtime.getRuntime().halt(0);
  }

  static void run(Path dir, Path out) throws Exception {
    var packs = dir.resolve("world/datapacks");
    try (var files = Files.walk(SCRIPTS.resolve("packs"))) {
      for (var file : files.toList()) {
        var target = packs.resolve(SCRIPTS.resolve("packs").relativize(file).toString());
        if (Files.isDirectory(file)) Files.createDirectories(target); else Files.copy(file, target);
      }
    }
    var server = boot(dir);
    long deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(180);
    while (!server.isReady()) {
      if (System.nanoTime() > deadline) throw new IllegalStateException("the server did not start");
      Thread.sleep(50);
    }
    server.executeBlocking(() -> {
      for (var command : List.of("tick freeze", "gamerule spawn_mobs false", "gamerule advance_time false",
          "gamerule advance_weather false", "forceload add -32 -32 47 47"))
        execute(server, command);
    });
    server.executeBlocking(() -> {
      for (int x = -2; x < 3; x++) for (int z = -2; z < 3; z++) server.overworld().getChunk(x, z);
    });
    // Entity sections of the loaded chunks are read in the background.
    while (!server.submit(() -> server.overworld().areEntitiesLoaded(0L) && server.overworld().isPositionEntityTicking(new net.minecraft.core.BlockPos(8, 100, 8))).get()) {
      if (System.nanoTime() > deadline) throw new IllegalStateException("the chunks did not load");
      Thread.sleep(50);
    }
    Thread.sleep(500);

    var facts = new JsonObject();
    facts.addProperty("game_time", server.submit(() -> server.overworld().getGameTime()).get());
    var scripts = new JsonObject();
    int commands = 0;
    List<Path> files;
    try (var list = Files.list(SCRIPTS)) { files = list.filter(p -> p.toString().endsWith(".txt")).sorted().toList(); }
    for (var file : files) {
      var rows = new JsonArray();
      boolean hold = false;
      for (var line : Files.readAllLines(file)) {
        if (line.isBlank() || line.startsWith("#")) continue;
        if (line.startsWith("@step ")) {
          int ticks = Integer.parseInt(line.substring(6));
          for (int left = ticks; left > 0; left -= hold ? 1 : ticks) {
            int now = hold ? 1 : ticks;
            server.executeBlocking(() -> server.tickRateManager().stepGameIfPaused(now));
            while (server.submit(() -> server.tickRateManager().isSteppingForward()).get()) Thread.sleep(hold ? 1 : 10);
            if (hold) server.executeBlocking(() -> {
              for (int x = -2; x < 3; x++) for (int z = -2; z < 3; z++) {
                server.overworld().setChunkForced(x, z, true);
                server.overworld().getChunk(x, z);
              }
            });
          }
          var row = new JsonObject();
          row.addProperty("step", ticks);
          rows.add(row);
          continue;
        }
        if (line.equals("@hold")) {
          hold = true;
          continue;
        }
        if (line.startsWith("@press ") || line.startsWith("@file ")) {
          var words = line.split(" ");
          rows.add(server.submit(() -> words[0].equals("@press") ? press(server, words) : file(server, words[1])).get());
          commands++;
          continue;
        }
        rows.add(server.submit(() -> execute(server, line)).get());
        commands++;
      }
      scripts.add(file.getFileName().toString().replace(".txt", ""), rows);
    }
    facts.add("scripts", scripts);
    // The names of slots and the numbers behind them.
    var slots = new JsonObject();
    net.minecraft.world.inventory.SlotRanges.allNames().forEach(name -> {
      var numbers = new JsonArray();
      net.minecraft.world.inventory.SlotRanges.nameToIds(name).slots().forEach((int slot) -> numbers.add(slot));
      slots.add(name, numbers);
    });
    facts.add("slots", slots);
    Files.writeString(out, new GsonBuilder().disableHtmlEscaping().create().toJson(facts));
    System.out.println("PASS: ran " + commands + " commands of " + files.size() + " scripts on the vanilla server");
  }

  /** A button of a structure block's screen, as the message its player gets names it. */
  static JsonObject press(MinecraftServer server, String[] words) {
    var level = server.overworld();
    var pos = new net.minecraft.core.BlockPos(Integer.parseInt(words[2]), Integer.parseInt(words[3]), Integer.parseInt(words[4]));
    var block = (net.minecraft.world.level.block.entity.StructureBlockEntity) level.getBlockEntity(pos);
    var said = switch (words[1]) {
      case "save" -> block.saveStructure() ? "save_success" : "save_failure";
      case "detect" -> block.detectSize() ? "size_success" : "size_failure";
      default -> !block.isStructureLoadable() ? "load_not_found" : block.placeStructureIfSameSize(level) ? "load_success" : "load_prepare";
    };
    var row = new JsonObject();
    row.addProperty("press", words[1]);
    row.add("at", new Gson().toJsonTree(new int[] {pos.getX(), pos.getY(), pos.getZ()}));
    row.addProperty("said", "structure_block." + said);
    return row;
  }

  static JsonObject file(MinecraftServer server, String name) {
    var id = net.minecraft.resources.Identifier.parse(name);
    var path = server.getWorldPath(net.minecraft.world.level.storage.LevelResource.GENERATED_DIR)
        .resolve(id.getNamespace()).resolve("structure").resolve(id.getPath() + ".nbt");
    var row = new JsonObject();
    row.addProperty("file", name);
    try {
      row.addProperty("nbt", !Files.exists(path) ? null
          : net.minecraft.nbt.NbtIo.readCompressed(path, net.minecraft.nbt.NbtAccounter.unlimitedHeap()).toString());
    } catch (java.io.IOException error) { throw new IllegalStateException(error); }
    return row;
  }

  /** One command from the server's source at the scripts' place: its result and what it says. */
  static JsonObject execute(MinecraftServer server, String command) {
    var row = new JsonObject();
    var messages = new JsonArray();
    var ops = server.registryAccess().createSerializationContext(JsonOps.INSTANCE);
    var results = new JsonArray();
    CommandSource sink = new CommandSource() {
      @Override public void sendSystemMessage(Component message) {
        messages.add(ComponentSerialization.CODEC.encodeStart(ops, message).getOrThrow());
      }
      @Override public boolean acceptsSuccess() { return true; }
      @Override public boolean acceptsFailure() { return true; }
      @Override public boolean shouldInformAdmins() { return false; }
    };
    var source = new CommandSourceStack(sink, new Vec3(8.5, 100, 8.5), Vec2.ZERO, server.overworld(),
        LevelBasedPermissionSet.OWNER, Component.literal("Server"), server)
        .withCallback((success, result) -> {
          var r = new JsonArray();
          r.add(success);
          r.add(result);
          results.add(r);
        });
    server.getCommands().performPrefixedCommand(source, command);
    row.addProperty("command", command);
    row.add("results", results);
    row.add("messages", messages);
    return row;
  }

  /** The dedicated server as `net.minecraft.server.Main` starts it, on a fresh world. */
  static DedicatedServer boot(Path dir) throws Exception {
    Files.createDirectories(dir);
    int port;
    try (var socket = new ServerSocket(0)) { port = socket.getLocalPort(); }
    var properties = dir.resolve("server.properties");
    Files.writeString(properties, String.join("\n", "online-mode=false", "server-port=" + port, "level-seed=20261020",
        "level-type=minecraft\\:flat", "generate-structures=false", "spawn-protection=0", "sync-chunk-writes=false",
        "difficulty=normal", "gamemode=survival", "pause-when-empty-seconds=0", ""));
    SharedConstants.tryDetectVersion();
    Bootstrap.bootStrap();
    Bootstrap.validate();
    var settings = new DedicatedServerSettings(properties);
    settings.forceSave();
    var services = Services.create(MinecraftServicesDiscoveryService.create(Proxy.NO_PROXY, SharedConstants.getCurrentVersion().id()), dir.toFile());
    var notifications = new NotificationManager();
    var access = LevelStorageSource.createDefault(dir).validateAndCreateAccess("world");
    var packs = ServerPacksSource.createPackRepository(access);
    var config = (WorldLoader.InitConfig) hidden("loadOrCreateConfig", 4).invoke(null, settings.getProperties(), null, false, packs);
    var create = hidden("createNewWorldData", 5);
    WorldStem stem = Util.<WorldStem>blockUntilDone(executor -> WorldLoader.load(config, context -> {
      try {
        @SuppressWarnings("unchecked")
        var data = (WorldLoader.DataLoadOutput<net.minecraft.world.level.storage.LevelDataAndDimensions.WorldDataAndGenSettings>)
            create.invoke(null, settings, context, context.datapackDimensions().lookupOrThrow(Registries.LEVEL_STEM), false, false);
        return data;
      } catch (ReflectiveOperationException error) { throw new IllegalStateException(error); }
    }, WorldStem::new, Util.backgroundExecutor(), executor)).get();
    access.saveDataTag(stem.worldDataAndGenSettings().data());
    return MinecraftServer.spin(thread -> {
      var server = new DedicatedServer(thread, access, packs, stem, Optional.empty(), settings, DataFixers.getDataFixer(),
          services, null, notifications);
      notifications.setServer(server);
      return server;
    });
  }

  static Method hidden(String name, int parameters) {
    for (var method : net.minecraft.server.Main.class.getDeclaredMethods())
      if (method.getName().equals(name) && method.getParameterCount() == parameters) {
        method.setAccessible(true);
        return method;
      }
    throw new IllegalStateException("no Main." + name);
  }
}
