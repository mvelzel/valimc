import java.lang.classfile.*;
import java.lang.constant.*;
import java.lang.instrument.*;
import java.nio.file.*;
import java.security.ProtectionDomain;
import java.util.*;

/**
 * An agent that notes which of Mojang's methods an oracle ran (VMC-030). With
 * `VALIMC_METHOD_TRACE=DIR` every oracle's JVM loads it (`java_tool.py`) and
 * writes `Class.method` of each method of a block, item, entity or menu that
 * ran to a file named after the oracle.
 */
public class MethodTrace {
  static final List<String> WATCHED = List.of("net/minecraft/world/level/block/", "net/minecraft/world/entity/",
      "net/minecraft/world/item/", "net/minecraft/world/inventory/", "net/minecraft/world/effect/",
      "net/minecraft/core/dispenser/", "net/minecraft/core/cauldron/");
  static final List<String> names = new ArrayList<>();
  public static volatile boolean[] hits = new boolean[1 << 17];

  public static void hit(int id) { hits[id] = true; }

  public static void premain(String directory, Instrumentation instrumentation) {
    instrumentation.addTransformer(new ClassFileTransformer() {
      @Override
      public byte[] transform(ClassLoader loader, String name, Class<?> redefined, ProtectionDomain domain, byte[] bytes) {
        if (name == null || WATCHED.stream().noneMatch(name::startsWith)) return null;
        try {
          return traced(loader, name, bytes);
        } catch (Throwable e) {
          e.printStackTrace();
          return null;
        }
      }
    });
    var command = System.getProperty("sun.java.command", "unknown").split(" ")[0];
    Runtime.getRuntime().addShutdownHook(new Thread(() -> {
      try {
        var out = new TreeSet<String>();
        synchronized (names) { for (int i = 0; i < names.size(); i++) if (hits[i]) out.add(names.get(i)); }
        Files.write(Path.of(directory, command + "-" + ProcessHandle.current().pid() + ".txt"), out);
      } catch (Exception e) { e.printStackTrace(); }
    }));
  }

  static byte[] traced(ClassLoader loader, String name, byte[] bytes) {
    var file = ClassFile.of(ClassFile.ClassHierarchyResolverOption.of(ClassHierarchyResolver.ofResourceParsing(loader)));
    var simple = name.substring(name.lastIndexOf('/') + 1).replace('$', '.');
    var self = ClassDesc.of("MethodTrace");
    var type = MethodTypeDesc.of(ConstantDescs.CD_void, ConstantDescs.CD_int);
    return file.transformClass(file.parse(bytes), (builder, element) -> {
      if (!(element instanceof MethodModel method) || method.code().isEmpty()
          || method.methodName().stringValue().startsWith("<") || method.methodName().stringValue().startsWith("lambda$")
          || (method.flags().flagsMask() & (ClassFile.ACC_SYNTHETIC | ClassFile.ACC_BRIDGE)) != 0) {
        builder.with(element);
        return;
      }
      int id;
      synchronized (names) { id = names.size(); names.add(simple + "." + method.methodName().stringValue()); }
      builder.transformMethod(method, MethodTransform.transformingCode(new CodeTransform() {
        @Override public void atStart(CodeBuilder code) { code.loadConstant(id).invokestatic(self, "hit", type); }
        @Override public void accept(CodeBuilder code, CodeElement e) { code.with(e); }
      }));
    });
  }
}
