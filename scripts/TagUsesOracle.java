import com.google.gson.*;
import java.lang.classfile.ClassFile;
import java.lang.classfile.instruction.FieldInstruction;
import java.lang.reflect.Modifier;
import java.nio.file.*;
import java.util.*;
import net.minecraft.SharedConstants;
import net.minecraft.server.Bootstrap;
import net.minecraft.tags.TagKey;

/**
 * The tags vanilla's server code names, with the classes that do (VMC-008b4): every read of a
 * `TagKey` constant in the game's own bytecode. Left out is what only writes vanilla's data
 * (`net/minecraft/data`, the bootstraps of registries that files hold) and what tests it.
 *
 * Usage: TagUsesOracle OUT.json: `{"block/air": ["world/level/block/SoulFireBlock", ...]}`
 */
public class TagUsesOracle {
  static final List<String> LEFT_OUT = List.of("net/minecraft/data/", "net/minecraft/gametest/", "net/minecraft/tags/", "net/minecraft/client/");

  public static void main(String[] args) throws Exception {
    SharedConstants.tryDetectVersion();
    Bootstrap.bootStrap();
    var uses = new TreeMap<String, TreeSet<String>>();
    var jar = Arrays.stream(System.getProperty("java.class.path").split(java.io.File.pathSeparator)).map(Path::of)
        .filter(p -> p.getFileName().toString().startsWith("server-")).findFirst().orElseThrow();
    int classes = 0;
    try (var files = FileSystems.newFileSystem(jar); var walk = Files.walk(files.getPath("net/minecraft"))) {
      for (var path : walk.filter(p -> p.toString().endsWith(".class")).toList()) {
        var name = path.toString().replace(".class", "");
        if (LEFT_OUT.stream().anyMatch(name::startsWith)) continue;
        classes++;
        for (var method : ClassFile.of().parse(Files.readAllBytes(path)).methods()) {
          // What a registry's files are written from; the running server reads the files.
          boolean bootstrap = method.methodName().stringValue().equals("bootstrap");
          var code = method.code();
          if (code.isEmpty() || bootstrap && dynamic(name)) continue;
          for (var element : code.get()) {
            if (!(element instanceof FieldInstruction read) || read.opcode() != java.lang.classfile.Opcode.GETSTATIC) continue;
            if (!read.typeSymbol().descriptorString().equals("Lnet/minecraft/tags/TagKey;")) continue;
            var field = Class.forName(read.owner().asInternalName().replace('/', '.')).getDeclaredField(read.name().stringValue());
            if (!Modifier.isStatic(field.getModifiers())) continue;
            field.setAccessible(true);
            var tag = (TagKey<?>) field.get(null);
            uses.computeIfAbsent(tag.registry().identifier().getPath() + "/" + tag.location().getPath(), k -> new TreeSet<>())
                .add(name.replace("net/minecraft/", "").replaceAll("\\$.*", ""));
          }
        }
      }
    }
    Files.writeString(Path.of(args[0]), new GsonBuilder().setPrettyPrinting().create().toJson(uses) + "\n");
    System.out.println("PASS: " + uses.size() + " tags named in " + classes + " classes");
  }

  /** The classes whose `bootstrap` only fills files: enchantments, trades, variants, dialogs. */
  static boolean dynamic(String name) {
    return !name.endsWith("/PoiTypes") && !name.endsWith("/CauldronInteractions");
  }
}
