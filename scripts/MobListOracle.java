import com.google.gson.*;
import java.lang.reflect.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.world.entity.ai.Brain;
import net.minecraft.world.entity.ai.behavior.*;
import net.minecraft.world.entity.ai.behavior.declarative.BehaviorBuilder;
import net.minecraft.world.entity.schedule.Activity;

/**
 * What each living type registers for its AI once its constructor ran
 * (VMC-043n): its goals and targets as `[priority, class, flags]`, and of a
 * brain its sensors and each activity's behaviours in order, what the
 * activity asks for and what it forgets when it ends. A behaviour is named
 * after its class, or, for one built from a lambda, after the class that
 * wrote it; a gate also names its children with their weights. A condition
 * put in front of a behaviour (`BehaviorBuilder.triggerIf`) is left out.
 */
public class MobListOracle {
  static Object get(Class<?> c, String name, Object of) throws Exception { return MobAiOracle.field(c, name).get(of); }

  static List<Object> fields(Object o) {
    var out = new ArrayList<Object>();
    for (Class<?> c = o.getClass(); c != null && c != Object.class; c = c.getSuperclass())
      for (var f : c.getDeclaredFields()) {
        if (Modifier.isStatic(f.getModifiers()) || f.getType().isPrimitive()) continue;
        try { f.setAccessible(true); var v = f.get(o); if (v != null) out.add(v); } catch (Exception e) { throw new RuntimeException(e); }
      }
    return out;
  }

  /** The children of a gate, with their weights if it shuffles them. */
  static String children(Object list, boolean weights) throws Exception {
    var out = new ArrayList<String>();
    for (var entry : (List<?>)get(ShufflingList.class, "entries", list))
      out.add(name(get(entry.getClass(), "data", entry)) + (weights ? "*" + get(entry.getClass(), "weight", entry) : ""));
    return "[" + String.join(", ", out) + "]";
  }

  static String name(Object behavior) throws Exception {
    if (behavior instanceof GateBehavior<?> gate) {
      var order = get(GateBehavior.class, "orderPolicy", gate).toString();
      return "Gate:" + order + ":" + get(GateBehavior.class, "runningPolicy", gate)
          + children(get(GateBehavior.class, "behaviors", gate), !order.equals("ORDERED"));
    }
    if (!(behavior instanceof OneShot<?>)) {
      Class<?> c = behavior.getClass();
      while (c.isAnonymousClass()) c = c.getSuperclass();
      return c.getSimpleName();
    }
    // `sequence(first, second)` is its second.
    for (var v : fields(behavior)) if (v instanceof OneShot<?> && behavior.getClass().getName().startsWith(BehaviorBuilder.class.getName())) {
      var second = Arrays.stream(behavior.getClass().getDeclaredFields()).filter(f -> f.getName().equals("val$second")).findFirst();
      if (second.isPresent()) { second.get().setAccessible(true); return name(second.get().get(behavior)); }
    }
    // Else the nearest lambda that is no condition says who wrote it.
    var queue = new ArrayDeque<Object>(List.of(behavior));
    var seen = Collections.newSetFromMap(new IdentityHashMap<Object, Boolean>());
    while (!queue.isEmpty()) {
      var o = queue.poll();
      if (o instanceof Enum<?> || !seen.add(o)) continue;
      var c = o.getClass().getName();
      int lambda = c.indexOf("$$Lambda");
      if (lambda > 0 && c.startsWith("net.minecraft.") && !(o instanceof java.util.function.Predicate) && !(o instanceof java.util.function.BiPredicate)) {
        var host = c.substring(c.lastIndexOf('.', lambda) + 1, lambda);
        if (host.equals("TriggerGate"))
          for (var v : fields(o)) if (v instanceof ShufflingList<?>) return "TriggerGate" + children(v, true);
        if (!host.startsWith("BehaviorBuilder")) return host;
      }
      if (lambda > 0 || c.startsWith("net.minecraft.world.entity.ai.behavior")) queue.addAll(fields(o));
    }
    return "triggerIf";
  }

  static String id(net.minecraft.world.entity.ai.memory.MemoryModuleType<?> m) {
    return BuiltInRegistries.MEMORY_MODULE_TYPE.getKey(m).getPath();
  }

  @SuppressWarnings("unchecked")
  static JsonElement brain(Brain<?> brain) throws Exception {
    var byPriority = (Map<Integer, Map<Activity, Set<Object>>>)get(Brain.class, "availableBehaviorsByPriority", brain);
    if (byPriority.isEmpty()) return JsonNull.INSTANCE;
    var out = new JsonObject();
    var sensors = new JsonArray();
    for (var s : ((Map<Object, ?>)get(Brain.class, "sensors", brain)).keySet())
      sensors.add(BuiltInRegistries.SENSOR_TYPE.getKey((net.minecraft.world.entity.ai.sensing.SensorType<?>)s).getPath());
    out.add("sensors", sensors);
    var activities = new TreeMap<String, JsonObject>();
    var asks = (Map<Activity, Set<com.mojang.datafixers.util.Pair<net.minecraft.world.entity.ai.memory.MemoryModuleType<?>, Object>>>)get(Brain.class, "activityRequirements", brain);
    var forgets = (Map<Activity, Set<net.minecraft.world.entity.ai.memory.MemoryModuleType<?>>>)get(Brain.class, "activityMemoriesToEraseWhenStopped", brain);
    for (var e : asks.entrySet()) {
      var a = new JsonObject();
      var needs = new TreeSet<String>(); var ends = new TreeSet<String>();
      for (var p : e.getValue()) needs.add(id(p.getFirst()) + ":" + p.getSecond().toString().toLowerCase());
      for (var m : forgets.getOrDefault(e.getKey(), Set.of())) ends.add(id(m));
      a.add("requires", new Gson().toJsonTree(needs)); a.add("erases", new Gson().toJsonTree(ends)); a.add("behaviors", new JsonArray());
      activities.put(e.getKey().getName(), a);
    }
    for (var p : byPriority.entrySet())
      for (var a : p.getValue().entrySet())
        for (var b : a.getValue()) {
          var row = new JsonArray(); row.add(p.getKey()); row.add(name(b));
          activities.get(a.getKey().getName()).getAsJsonArray("behaviors").add(row);
        }
    var all = new JsonObject(); activities.forEach(all::add); out.add("activities", all);
    return out;
  }

  public static void main(String[] args) throws Exception {
    var level = MobAiOracle.setup();
    var types = new TreeMap<String, JsonObject>();
    int mobs = 0;
    for (var type : BuiltInRegistries.ENTITY_TYPE) {
      if (!net.minecraft.world.entity.ai.attributes.DefaultAttributes.hasSupplier(type)) continue;
      var name = BuiltInRegistries.ENTITY_TYPE.getKey(type).toString();
      var row = new JsonObject();
      // A player, a mannequin and an armour stand think nothing.
      boolean mob = !List.of("minecraft:player", "minecraft:mannequin", "minecraft:armor_stand").contains(name);
      row.addProperty("mob", mob);
      if (mob) {
        var m = MobAiOracle.mob(name, level); mobs++;
        row.add("goals", MobAiOracle.goals((net.minecraft.world.entity.ai.goal.GoalSelector)get(net.minecraft.world.entity.Mob.class, "goalSelector", m)));
        row.add("targets", MobAiOracle.goals((net.minecraft.world.entity.ai.goal.GoalSelector)get(net.minecraft.world.entity.Mob.class, "targetSelector", m)));
        row.add("brain", brain(m.getBrain()));
      }
      types.put(name, row);
      // A villager's brain is another as a baby and as a farmer.
      if (name.equals("minecraft:villager")) for (var variant : List.of("baby", "farmer")) {
        var v = (net.minecraft.world.entity.npc.villager.Villager)MobAiOracle.mob(name, level);
        if (variant.equals("baby")) v.setAge(-24000);
        else v.setVillagerData(v.getVillagerData().withProfession(level.registryAccess(), net.minecraft.world.entity.npc.villager.VillagerProfession.FARMER));
        v.refreshBrain(level);
        var other = row.deepCopy(); other.add("brain", brain(v.getBrain()));
        types.put(name + "#" + variant, other);
      }
    }
    var all = new JsonObject(); types.forEach(all::add);
    var out = new JsonObject(); out.addProperty("version", Pin.VERSION); out.add("types", all);
    Files.writeString(java.nio.file.Path.of(args[0]), new GsonBuilder().setPrettyPrinting().disableHtmlEscaping().create().toJson(out) + "\n");
    System.out.println("PASS: goals, targets and brains of " + mobs + " mobs among " + (types.size() - 2) + " living types, and a baby's and a farmer's.");
  }
}
