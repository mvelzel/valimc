import com.google.gson.*;
import com.mojang.serialization.*;
import java.lang.reflect.*;
import java.nio.file.*;
import java.util.*;
import java.util.stream.Stream;
import net.minecraft.core.BlockPos;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.nbt.*;
import net.minecraft.server.level.ServerLevel;
import net.minecraft.util.ProblemReporter;
import net.minecraft.world.entity.*;
import net.minecraft.world.level.block.entity.BlockEntity;
import net.minecraft.world.level.storage.*;

/**
 * What vanilla saves of every entity and block entity type (VMC-053q1), for
 * `/data` and the commands that take entity or block data: per type the
 * compound of a fresh one (`Entity.saveWithoutId`, `saveWithFullMetadata`)
 * without what is its own (`UUID`, `Pos`, `x`, `y`, `z`) or drawn at random,
 * and every name its loading reads, seen by loading through a `ValueInput`
 * that notes them.
 *
 *     SavedDataOracle DIR OUT
 */
public class SavedDataOracle {
  public static void main(String[] args) throws Exception {
    try {
      var server = CommandScriptOracle.boot(Path.of(args[0]));
      while (!server.isReady()) Thread.sleep(50);
      var facts = server.submit(() -> {
        var root = new JsonObject();
        root.add("entities", entities(server.overworld()));
        root.add("block_entities", blockEntities(server.overworld()));
        return root;
      }).get();
      Files.writeString(Path.of(args[1]), new GsonBuilder().setPrettyPrinting().disableHtmlEscaping().create().toJson(facts) + "\n");
      System.out.println("PASS: the saved data of " + facts.getAsJsonObject("entities").size() + " entity types and "
          + facts.getAsJsonObject("block_entities").size() + " block entity types");
    } catch (Throwable error) {
      error.printStackTrace();
      Runtime.getRuntime().halt(1);
    }
    System.out.flush();
    Runtime.getRuntime().halt(0);
  }

  static JsonObject entities(ServerLevel level) {
    var out = new JsonObject();
    for (var type : BuiltInRegistries.ENTITY_TYPE) {
      var id = EntityType.getKey(type).toString();
      if (id.equals("minecraft:player")) continue;
      var saves = new ArrayList<CompoundTag>();
      var names = new TreeSet<String>();
      for (int i = 0; i < 4; i++) {
        var entity = type.create(level, EntitySpawnReason.COMMAND);
        if (entity == null) break;
        var saved = TagValueOutput.createWithContext(ProblemReporter.DISCARDING, level.registryAccess());
        try { entity.saveWithoutId(saved); }
        catch (net.minecraft.ReportedException unready) {
          // A frame has no direction before it is placed or loaded.
          entity = type.create(level, EntitySpawnReason.COMMAND);
          entity.load(TagValueInput.create(ProblemReporter.DISCARDING, level.registryAccess(), new CompoundTag()));
          saved = TagValueOutput.createWithContext(ProblemReporter.DISCARDING, level.registryAccess());
          entity.saveWithoutId(saved);
        }
        var tag = saved.buildResult();
        saves.add(tag);
        if (i == 0) {
          for (var given : List.of(new CompoundTag(), tag.copy(), raised(tag))) {
            var other = type.create(level, EntitySpawnReason.COMMAND);
            other.load(noting(TagValueInput.create(ProblemReporter.DISCARDING, level.registryAccess(), given), names));
          }
        }
      }
      if (saves.isEmpty()) continue;
      out.add(id, row(saves, names, Set.of("UUID", "Pos")));
    }
    return out;
  }

  /** `tag` with every flag set: some names are read only then (`ChestedHorse`'s `Items`). */
  static CompoundTag raised(CompoundTag tag) {
    var out = tag.copy();
    for (var key : tag.keySet()) if (tag.get(key) instanceof ByteTag) out.putByte(key, (byte) 1);
    return out;
  }

  static JsonObject blockEntities(ServerLevel level) {
    var out = new JsonObject();
    for (var type : BuiltInRegistries.BLOCK_ENTITY_TYPE) {
      var id = BuiltInRegistries.BLOCK_ENTITY_TYPE.getKey(type).toString();
      net.minecraft.world.level.block.state.BlockState state = null;
      for (var block : BuiltInRegistries.BLOCK) if (type.isValid(block.defaultBlockState())) { state = block.defaultBlockState(); break; }
      var saves = new ArrayList<CompoundTag>();
      var names = new TreeSet<String>();
      for (int i = 0; i < 4; i++) {
        BlockEntity entity = type.create(BlockPos.ZERO, state);
        entity.setLevel(level);
        // A moving piston has no direction before it is placed or loaded.
        if (id.equals("minecraft:piston")) entity.loadWithComponents(TagValueInput.create(ProblemReporter.DISCARDING, level.registryAccess(), new CompoundTag()));
        var tag = entity.saveWithFullMetadata(level.registryAccess());
        saves.add(tag);
        if (i == 0) {
          for (var given : List.of(new CompoundTag(), tag.copy())) {
            var other = type.create(BlockPos.ZERO, state);
            other.setLevel(level);
            other.loadWithComponents(noting(TagValueInput.create(ProblemReporter.DISCARDING, level.registryAccess(), given), names));
          }
        }
      }
      out.add(id, row(saves, names, Set.of("x", "y", "z")));
    }
    return out;
  }

  static JsonObject row(List<CompoundTag> saves, Set<String> names, Set<String> own) {
    var fresh = new CompoundTag();
    for (var key : new TreeSet<>(saves.get(0).keySet())) {
      if (own.contains(key)) continue;
      var value = saves.get(0).get(key);
      if (saves.stream().allMatch(s -> value.equals(s.get(key)))) fresh.put(key, value);
      names.add(key);
    }
    names.removeAll(own);
    var row = new JsonObject();
    // Sorted, so that equal facts are equal text.
    row.addProperty("saved", new SnbtPrinter().print(fresh));
    var list = new JsonArray();
    names.forEach(list::add);
    row.add("names", list);
    return row;
  }

  static class SnbtPrinter {
    String print(Tag tag) {
      if (tag instanceof CompoundTag compound) {
        var parts = new ArrayList<String>();
        for (var key : new TreeSet<>(compound.keySet())) parts.add(StringTag.quoteAndEscape(key) + ":" + print(compound.get(key)));
        return "{" + String.join(",", parts) + "}";
      }
      if (tag instanceof ListTag list) {
        var parts = new ArrayList<String>();
        for (var entry : list) parts.add(print(entry));
        return "[" + String.join(",", parts) + "]";
      }
      return tag.toString();
    }
  }

  /** `input`, noting every name read of it. */
  static ValueInput noting(ValueInput input, Set<String> names) {
    return (ValueInput) Proxy.newProxyInstance(SavedDataOracle.class.getClassLoader(), new Class<?>[]{ValueInput.class}, (proxy, method, args) -> {
      if (args != null && args[0] instanceof String name) names.add(name);
      if (args != null && args[0] instanceof MapCodec<?> codec) codec.keys(JsonOps.INSTANCE).forEach(k -> names.add(k.getAsString()));
      try { return method.invoke(input, args); }
      catch (InvocationTargetException error) { throw error.getCause(); }
    });
  }
}
