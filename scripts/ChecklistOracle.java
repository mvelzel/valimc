import com.google.gson.*;
import java.lang.reflect.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.Registry;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.world.entity.EntityType;
import net.minecraft.world.level.block.DispenserBlock;

/**
 * What vanilla has, for the checklist (VMC-030). `registries` names what each
 * built-in registry holds that gameplay reads. `behaviours` lists what classes
 * of blocks, items, block entities and entities do that their common base does
 * not: every inherited method a class writes anew, as `Class.method`, with the
 * registered things that run it. `dispensers` are the items with a dispenser
 * behaviour of their own, by its class.
 */
public class ChecklistOracle {
  static final Gson JSON = new GsonBuilder().disableHtmlEscaping().setPrettyPrinting().create();

  /** Whether a class or interface `c` extends below the bases has a method like `m`. */
  static boolean inherited(Class<?> c, Method m) {
    var above = new ArrayDeque<Class<?>>();
    if (c.getSuperclass() != null) above.add(c.getSuperclass());
    above.addAll(Arrays.asList(c.getInterfaces()));
    while (!above.isEmpty()) {
      var up = above.poll();
      if (up == Object.class) continue;
      for (var o : up.getDeclaredMethods())
        if (o.getName().equals(m.getName()) && o.getParameterCount() == m.getParameterCount()
            && !Modifier.isStatic(o.getModifiers()) && !Modifier.isPrivate(o.getModifiers())) return true;
      if (up.getSuperclass() != null) above.add(up.getSuperclass());
      above.addAll(Arrays.asList(up.getInterfaces()));
    }
    return false;
  }

  static String simple(Class<?> c) {
    var name = c.getName();
    return name.substring(name.lastIndexOf('.') + 1).replace('$', '.');
  }

  /** The methods an instance of `c` runs, each from the lowest class that writes it. */
  static void behaviours(Class<?> c, Set<Class<?>> bases, String who, Map<String, TreeSet<String>> out) {
    var seen = new HashSet<String>();
    for (var up = c; up != null && up != Object.class && !bases.contains(up); up = up.getSuperclass())
      for (var m : up.getDeclaredMethods()) {
        if (Modifier.isStatic(m.getModifiers()) || Modifier.isPrivate(m.getModifiers()) || m.isSynthetic() || m.isBridge()) continue;
        if (!inherited(up, m) || !seen.add(m.getName() + "/" + m.getParameterCount())) continue;
        out.computeIfAbsent(simple(up) + "." + m.getName(), k -> new TreeSet<>()).add(who);
      }
  }

  static String path(Object id) { return id.toString().replaceFirst("^minecraft:", ""); }

  @SuppressWarnings({"unchecked", "rawtypes"})
  public static void main(String[] args) throws Exception {
    net.minecraft.SharedConstants.tryDetectVersion();
    net.minecraft.server.Bootstrap.bootStrap();
    var root = new TreeMap<String, Object>();

    var registries = new TreeMap<String, Object>();
    for (var registry : BuiltInRegistries.REGISTRY) {
      var names = new TreeSet<String>();
      for (var id : ((Registry<?>)registry).keySet()) names.add(path(id));
      registries.put(path(((Registry)registry).key().identifier()), names);
    }
    root.put("registries", registries);

    var kinds = new TreeMap<String, Object>();
    var blocks = new TreeMap<String, TreeSet<String>>();
    var blockBases = Set.<Class<?>>of(net.minecraft.world.level.block.Block.class);
    for (var block : BuiltInRegistries.BLOCK)
      behaviours(block.getClass(), blockBases, path(BuiltInRegistries.BLOCK.getKey(block)), blocks);
    kinds.put("block", blocks);

    var items = new TreeMap<String, TreeSet<String>>();
    for (var item : BuiltInRegistries.ITEM)
      behaviours(item.getClass(), Set.of(net.minecraft.world.item.Item.class), path(BuiltInRegistries.ITEM.getKey(item)), items);
    kinds.put("item", items);

    // What a type makes is only known by its class, which the constants of `EntityTypes` name.
    var entities = new TreeMap<String, TreeSet<String>>();
    var classes = new TreeMap<String, String>();
    for (var field : net.minecraft.world.entity.EntityTypes.class.getDeclaredFields()) {
      if (!Modifier.isStatic(field.getModifiers()) || !(field.getGenericType() instanceof ParameterizedType type)
          || type.getRawType() != EntityType.class) continue;
      field.setAccessible(true);
      var argument = type.getActualTypeArguments()[0];
      if (!(argument instanceof Class<?> c)) throw new IllegalStateException(field.toString());
      var name = path(BuiltInRegistries.ENTITY_TYPE.getKey((EntityType<?>)field.get(null)));
      classes.put(name, simple(c));
      behaviours(c, Set.of(net.minecraft.world.entity.Entity.class), name, entities);
    }
    kinds.put("entity", entities);
    root.put("entity_classes", classes);

    var blockEntities = new TreeMap<String, TreeSet<String>>();
    for (var field : net.minecraft.world.level.block.entity.BlockEntityTypes.class.getDeclaredFields()) {
      if (!Modifier.isStatic(field.getModifiers()) || !(field.getGenericType() instanceof ParameterizedType type)) continue;
      if (!(type.getActualTypeArguments()[0] instanceof Class<?> c)) continue;
      field.setAccessible(true);
      if (field.get(null) instanceof net.minecraft.world.level.block.entity.BlockEntityType<?> t)
        behaviours(c, Set.of(net.minecraft.world.level.block.entity.BlockEntity.class), path(BuiltInRegistries.BLOCK_ENTITY_TYPE.getKey(t)), blockEntities);
    }
    kinds.put("block_entity", blockEntities);
    root.put("behaviours", kinds);

    var dispensers = new TreeMap<String, String>();
    // The item's own list of behaviours (its `dispense_behavior`), by their types.
    var behaviours = StructureOracle.serverRegistries().lookupOrThrow(net.minecraft.core.registries.Registries.DISPENSE_BEHAVIOR);
    for (var item : BuiltInRegistries.ITEM) {
      var own = item.components().get(net.minecraft.core.component.DataComponents.DISPENSE_BEHAVIOR);
      if (own == null) continue;
      var list = own.unwrapKey().map(k -> behaviours.getOrThrow(k).value()).orElseGet(own::value);
      dispensers.put(path(BuiltInRegistries.ITEM.getKey(item)), list.stream()
          .map(b -> path(BuiltInRegistries.DISPENSE_BEHAVIOR_TYPE.getKey(b.codec()))).collect(java.util.stream.Collectors.joining(" ")));
    }
    root.put("dispensers", dispensers);
    Files.writeString(Path.of(args[0]), JSON.toJson(root));
  }
}
