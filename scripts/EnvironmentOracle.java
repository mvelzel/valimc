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
 * dimension types, each as its codec writes it.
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
  public static void main(String[] a) throws Exception {
    var access = WorldgenFactsOracle.loadRegistries(List.of()); var ops = access.createSerializationContext(JsonOps.INSTANCE);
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
