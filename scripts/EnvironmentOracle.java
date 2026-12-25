import com.google.gson.*;
import com.mojang.serialization.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.*;
import net.minecraft.core.registries.*;
import net.minecraft.world.attribute.*;
import net.minecraft.world.level.dimension.DimensionType;
import net.minecraft.world.timeline.Timeline;

/**
 * Environment attributes (VMC-008c3): `EnvironmentOracle facts OUT` writes every attribute with
 * its type, default, bounds and flags, what weather makes of them, and vanilla's timelines and
 * dimension types, each as its codec writes it. `EnvironmentOracle biomes OUT` writes the attributes
 * of every biome (VMC-053r8). `EnvironmentOracle values PACK OUT SEED COUNT` lays the layers of a level
 * over each other as `EnvironmentAttributeSystem` does, for the dimension types, biomes, timelines and
 * clocks of a pack at random times in random weather, and writes every value something changes.
 */
public class EnvironmentOracle {
  static JsonObject sorted(Map<String, JsonElement> rows) { var out = new JsonObject(); new TreeMap<>(rows).forEach(out::add); return out; }
  static JsonElement canonical(JsonElement e) {
    if (e instanceof JsonObject o) { var rows = new HashMap<String, JsonElement>(); o.entrySet().forEach(x -> rows.put(x.getKey(), canonical(x.getValue()))); return sorted(rows); }
    if (e instanceof JsonArray a) { var out = new JsonArray(); a.forEach(x -> out.add(canonical(x))); return out; }
    return e;
  }
  static <T> JsonElement write(DynamicOps<JsonElement> ops, Codec<T> codec, T value) { return canonical(codec.encodeStart(ops, value).getOrThrow()); }
  @SuppressWarnings({"unchecked", "rawtypes"})
  static JsonObject attribute(DynamicOps<JsonElement> ops, EnvironmentAttribute attribute) {
    var out = new JsonObject(); var type = attribute.type();
    out.addProperty("type", BuiltInRegistries.ATTRIBUTE_TYPE.getKey(type).getPath());
    out.add("default", write(ops, attribute.valueCodec(), attribute.defaultValue()));
    if (attribute.defaultValue() instanceof Float) {
      // The bounds are what the ends of all floats become.
      for (var end : Map.of("min", Float.NEGATIVE_INFINITY, "max", Float.POSITIVE_INFINITY).entrySet()) {
        float bound = (Float) attribute.sanitizeValue(end.getValue()); if (Float.isFinite(bound)) out.addProperty(end.getKey(), bound);
      }
    }
    out.addProperty("synced", attribute.isSyncable()); out.addProperty("positional", attribute.isPositional());
    out.addProperty("exact_biome", attribute.isFullResolutionBiomes());
    return out;
  }
  static <T> JsonObject elements(RegistryAccess access, DynamicOps<JsonElement> ops, net.minecraft.resources.ResourceKey<Registry<T>> key, Codec<T> codec) {
    var rows = new HashMap<String, JsonElement>();
    access.lookupOrThrow(key).listElements().forEach(h -> rows.put(h.key().identifier().toString(), write(ops, codec, h.value())));
    return sorted(rows);
  }
  static void biomes(RegistryAccess access, DynamicOps<JsonElement> ops, Path out) throws Exception {
    var rows = new HashMap<String, JsonElement>();
    access.lookupOrThrow(Registries.BIOME).listElements().forEach(h -> rows.put(h.key().identifier().toString(), write(ops, EnvironmentAttributeMap.CODEC, h.value().getAttributes())));
    Files.writeString(out, new GsonBuilder().disableHtmlEscaping().create().toJson(sorted(rows)));
    System.out.println("PASS: the attributes of " + rows.size() + " biomes");
    System.exit(0);
  }
  static JsonElement shown(DynamicOps<JsonElement> ops, EnvironmentAttribute attribute, Object value) {
    if (value instanceof Float f) return new JsonPrimitive((double) f);
    if (value instanceof org.joml.Vector3fc v) return parts(v.x(), v.y(), v.z());
    if (value instanceof org.joml.Vector4fc v) return parts(v.x(), v.y(), v.z(), v.w());
    return write(ops, attribute.valueCodec(), value);
  }
  static JsonArray parts(float... parts) { var out = new JsonArray(); for (float part : parts) out.add((double) part); return out; }
  static class Moment implements net.minecraft.world.clock.ClockManager, WeatherAttributes.WeatherAccess {
    final Map<String, Long> ticks = new TreeMap<>(); float rain, thunder;
    public float rainLevel() { return rain; }
    public float thunderLevel() { return thunder; }
    public net.minecraft.world.clock.ClockInstance getInstance(Holder<net.minecraft.world.clock.WorldClock> clock) {
      long now = ticks.get(clock.getRegisteredName());
      return new net.minecraft.world.clock.ClockInstance() {
        public long totalTicks() { return now; }
        public float partialTick() { return 0; }
        public float rate() { return 1; }
        public boolean isPaused() { return false; }
      };
    }
  }
  static void values(Path pack, Path out, long seed, int count) throws Exception {
    var access = WorldgenFactsOracle.loadRegistries(List.of(pack)); var ops = access.createSerializationContext(JsonOps.INSTANCE);
    var random = new Random(seed); var rows = new JsonArray(); int values = 0;
    var types = access.lookupOrThrow(Registries.DIMENSION_TYPE).listElements().toList(); var biomes = access.lookupOrThrow(Registries.BIOME).listElements().toList();
    var clocks = access.lookupOrThrow(Registries.WORLD_CLOCK).listElements().toList();
    for (int i = 0; i < count; i++) {
      var type = types.get(i % types.size()); var moment = new Moment(); var row = new JsonObject();
      // Around the hours of a day, at any time of a month, or anywhere.
      for (var clock : clocks) moment.ticks.put(clock.getRegisteredName(), switch (random.nextInt(3)) {
        case 0 -> random.nextInt(8) * 24000L + random.nextInt(25) * 1000 + random.nextInt(5) - 2;
        case 1 -> (long) random.nextInt(200000);
        default -> random.nextLong() >> 24;
      });
      if (random.nextBoolean()) { moment.rain = random.nextInt(4) == 0 ? 1 : random.nextFloat(); moment.thunder = random.nextBoolean() ? 0 : moment.rain * random.nextFloat(); }
      var biome = random.nextInt(5) == 0 ? null : biomes.get(random.nextInt(biomes.size()));
      var builder = EnvironmentAttributeSystem.builder().addConstantLayer(type.value().attributes());
      if (biome != null) for (var attribute : biome.value().getAttributes().keySet()) biomeLayer(builder, attribute, biome.value().getAttributes());
      type.value().timelines().forEach(timeline -> builder.addTimelineLayer(timeline, moment));
      WeatherAttributes.addBuiltinLayers(builder, moment);
      var system = builder.build(); var shown = new JsonObject();
      BuiltInRegistries.ENVIRONMENT_ATTRIBUTE.entrySet().forEach(e -> {
        EnvironmentAttribute attribute = e.getValue(); Object value = system.getValue(attribute, net.minecraft.world.phys.Vec3.ZERO);
        if (!value.equals(attribute.defaultValue())) shown.add(e.getKey().identifier().toString(), shown(ops, attribute, value));
      });
      row.addProperty("type", type.getRegisteredName()); if (biome != null) row.addProperty("biome", biome.getRegisteredName());
      var times = new JsonObject(); moment.ticks.forEach(times::addProperty); row.add("clocks", times);
      row.addProperty("rain", (double) moment.rain); row.addProperty("thunder", (double) moment.thunder); row.add("values", shown);
      rows.add(row); values += shown.size();
    }
    Files.writeString(out, rows.toString());
    System.out.println("PASS: " + values + " values of attributes at " + count + " moments in " + types.size() + " dimension types");
    System.exit(0);
  }
  static <V> void biomeLayer(EnvironmentAttributeSystem.Builder builder, EnvironmentAttribute<V> attribute, EnvironmentAttributeMap map) {
    builder.addConstantLayer(attribute, base -> map.applyModifier(attribute, base));
  }
  public static void main(String[] a) throws Exception {
    if (a[0].equals("values")) { values(Path.of(a[1]), Path.of(a[2]), Long.parseLong(a[3]), Integer.parseInt(a[4])); return; }
    var access = WorldgenFactsOracle.loadRegistries(List.of()); var ops = access.createSerializationContext(JsonOps.INSTANCE);
    if (a[0].equals("biomes")) { biomes(access, ops, Path.of(a[1])); return; }
    var out = new JsonObject(); var attributes = new HashMap<String, JsonElement>();
    BuiltInRegistries.ENVIRONMENT_ATTRIBUTE.entrySet().forEach(e -> attributes.put(e.getKey().identifier().toString(), attribute(ops, e.getValue())));
    out.add("attributes", sorted(attributes));
    var activities = new JsonArray(); new TreeSet<>(BuiltInRegistries.ACTIVITY.keySet().stream().map(Object::toString).toList()).forEach(activities::add); out.add("activities", activities);
    var weather = new JsonObject();
    weather.add("rain", write(ops, EnvironmentAttributeMap.CODEC, WeatherAttributes.RAIN)); weather.add("thunder", write(ops, EnvironmentAttributeMap.CODEC, WeatherAttributes.THUNDER));
    out.add("weather", weather);
    out.add("timelines", elements(access, ops, Registries.TIMELINE, Timeline.DIRECT_CODEC));
    out.add("dimension_types", elements(access, ops, Registries.DIMENSION_TYPE, DimensionType.DIRECT_CODEC));
    Files.writeString(Path.of(a[1]), new GsonBuilder().disableHtmlEscaping().create().toJson(out));
    System.out.println("PASS: " + attributes.size() + " attributes");
    System.exit(0);
  }
}
