import com.google.gson.*;
import com.mojang.serialization.Codec;
import com.mojang.serialization.JsonOps;
import java.lang.reflect.Proxy;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.*;
import net.minecraft.core.registries.*;
import net.minecraft.resources.RegistryOps;
import net.minecraft.world.attribute.*;
import net.minecraft.world.clock.ClockManager;
import net.minecraft.world.level.biome.Biome;
import net.minecraft.world.level.dimension.DimensionType;
import net.minecraft.world.phys.Vec3;
import net.minecraft.world.timeline.Timeline;
import org.joml.Vector3fc;
import org.joml.Vector4fc;

/**
 * What the world is like at a place and time (VMC-060b2).
 *
 * <p>`facts OUT`: every environment attribute with its type, default and range, and what the
 * dimensions, biomes, timelines and the weather make of them, in vanilla's own encoding. `cases
 * OUT`: the values vanilla's `EnvironmentAttributeSystem` has for each dimension in some biomes, at
 * times of the clock and in weathers. A float is its bits.
 */
public class EnvironmentAttributeOracle {
  // Lists of mobs, which `Data.SpawnFacts` has in another form.
  static final Set<String> LEFT = Set.of("minecraft:gameplay/natural_mob_spawns");
  static final Map<String, String> DIMENSIONS = new TreeMap<>(Map.of(
      "minecraft:overworld", "minecraft:overworld", "minecraft:the_nether", "minecraft:the_nether",
      "minecraft:the_end", "minecraft:the_end"));

  static HolderLookup.Provider registries;
  static RegistryOps<JsonElement> ops;

  public static void main(String[] args) throws Exception {
    registries = StructureOracle.serverRegistries();
    ops = registries.createSerializationContext(JsonOps.INSTANCE);
    var out = args[0].equals("facts") ? facts() : cases();
    var gson = args[0].equals("facts") ? new GsonBuilder().setPrettyPrinting().disableHtmlEscaping().create() : new Gson();
    Files.writeString(Path.of(args[1]), gson.toJson(out) + "\n");
    System.out.println("PASS: environment attributes: " + args[0]);
  }

  static String id(EnvironmentAttribute<?> attribute) {
    return BuiltInRegistries.ENVIRONMENT_ATTRIBUTE.getKey(attribute).toString();
  }

  static List<EnvironmentAttribute<?>> attributes() {
    var all = new ArrayList<EnvironmentAttribute<?>>();
    BuiltInRegistries.ENVIRONMENT_ATTRIBUTE.stream().filter(a -> !LEFT.contains(id(a)))
        .sorted(Comparator.comparing(EnvironmentAttributeOracle::id)).forEach(all::add);
    return all;
  }

  static <T> JsonElement json(Codec<T> codec, T value) {
    return codec.encodeStart(ops, value).getOrThrow();
  }

  static JsonObject map(EnvironmentAttributeMap map) {
    var out = new JsonObject();
    json(EnvironmentAttributeMap.CODEC, map).getAsJsonObject().entrySet().stream()
        .filter(e -> !LEFT.contains(e.getKey())).sorted(Map.Entry.comparingByKey())
        .forEach(e -> out.add(e.getKey(), e.getValue()));
    return out;
  }

  static JsonObject facts() {
    var out = new JsonObject();
    var all = new JsonObject();
    for (var attribute : attributes()) all.add(id(attribute), attribute(attribute));
    out.add("attributes", all);
    var dimensions = new JsonObject();
    DIMENSIONS.forEach((name, type) -> {
      var row = new JsonObject();
      var dimension = dimension(type);
      row.add("attributes", map(dimension.attributes()));
      var lines = new JsonArray();
      dimension.timelines().forEach(t -> lines.add(t.unwrapKey().orElseThrow().identifier().toString()));
      row.add("timelines", lines);
      // `Level.canHaveWeather`.
      row.addProperty("weather", dimension.hasSkyLight() && !dimension.hasCeiling() && !name.equals("minecraft:the_end"));
      dimensions.add(name, row);
    });
    out.add("dimensions", dimensions);
    var biomes = new TreeMap<String, JsonElement>();
    registries.lookupOrThrow(Registries.BIOME).listElements()
        .forEach(b -> biomes.put(b.key().identifier().toString(), map(b.value().getAttributes())));
    out.add("biomes", new Gson().toJsonTree(biomes));
    var timelines = new TreeMap<String, JsonElement>();
    registries.lookupOrThrow(Registries.TIMELINE).listElements().forEach(t -> {
      var row = json(Timeline.DIRECT_CODEC, t.value()).getAsJsonObject();
      row.remove("time_markers");
      timelines.put(t.key().identifier().toString(), row);
    });
    out.add("timelines", new Gson().toJsonTree(timelines));
    out.add("rain", map(WeatherAttributes.RAIN));
    out.add("thunder", map(WeatherAttributes.THUNDER));
    return out;
  }

  @SuppressWarnings("unchecked")
  static <T> JsonObject attribute(EnvironmentAttribute<T> attribute) {
    var row = new JsonObject();
    row.addProperty("type", BuiltInRegistries.ATTRIBUTE_TYPE.getKey(attribute.type()).getPath());
    row.add("default", json(attribute.valueCodec(), attribute.defaultValue()));
    row.addProperty("positional", attribute.isPositional());
    if (attribute.defaultValue() instanceof Float) {
      var range = new JsonArray();
      for (float end : new float[] {Float.NEGATIVE_INFINITY, Float.POSITIVE_INFINITY}) {
        float at = (Float) attribute.sanitizeValue((T) (Float) end);
        range.add(Float.isInfinite(at) ? JsonNull.INSTANCE : new JsonPrimitive(at));
      }
      row.add("range", range);
    }
    return row;
  }

  static DimensionType dimension(String type) {
    return registries.lookupOrThrow(Registries.DIMENSION_TYPE)
        .getOrThrow(net.minecraft.resources.ResourceKey.create(Registries.DIMENSION_TYPE, net.minecraft.resources.Identifier.parse(type))).value();
  }

  static long time;
  static float rain, thunder;

  static JsonObject cases() {
    var random = new Random(60);
    var clock = Proxy.newProxyInstance(EnvironmentAttributeOracle.class.getClassLoader(), new Class<?>[] {ClockManager.class},
        (proxy, method, a) -> {
          if (!method.getName().equals("getInstance")) throw new UnsupportedOperationException(method.getName());
          return Proxy.newProxyInstance(EnvironmentAttributeOracle.class.getClassLoader(), new Class<?>[] {method.getReturnType()},
              (p, m, b) -> switch (m.getName()) {
                case "totalTicks" -> time;
                default -> throw new UnsupportedOperationException(m.getName());
              });
        });
    var weather = new WeatherAttributes.WeatherAccess() {
      public float rainLevel() { return rain; }
      public float thunderLevel() { return thunder; }
    };
    var biomes = new ArrayList<Holder.Reference<Biome>>();
    registries.lookupOrThrow(Registries.BIOME).listElements().sorted(Comparator.comparing(b -> b.key().identifier().toString())).forEach(biomes::add);
    // Every keyframe of the day with its neighbours, and times between and far on.
    var times = new TreeSet<Long>();
    registries.lookupOrThrow(Registries.TIMELINE).listElements().forEach(t ->
        json(Timeline.DIRECT_CODEC, t.value()).getAsJsonObject().getAsJsonObject("tracks").entrySet().forEach(track ->
            track.getValue().getAsJsonObject().getAsJsonArray("keyframes").forEach(k -> {
              long at = k.getAsJsonObject().get("ticks").getAsLong();
              for (long d = -1; d <= 1; d++) times.add(Math.max(0, at + d));
            })));
    for (int i = 0; i < 150; i++) times.add((long) random.nextInt(24000));
    for (int i = 0; i < 50; i++) times.add(random.nextLong(3_000_000_000L));
    float[][] weathers = {{0, 0}, {1, 0}, {1, 1}, {.37F, 0}, {.8F, .25F}};
    var rows = new JsonArray();
    int turn = 0;
    for (var name : DIMENSIONS.keySet()) {
      var dimension = dimension(DIMENSIONS.get(name));
      for (var at : times) {
        time = at;
        rain = weathers[turn % 5][0];
        thunder = weathers[turn % 5][1];
        var biome = biomes.get(turn++ % biomes.size());
        var builder = EnvironmentAttributeSystem.builder().addConstantLayer(dimension.attributes());
        for (var attribute : biome.value().getAttributes().keySet()) biome(builder, attribute, biome.value());
        dimension.timelines().forEach(t -> builder.addTimelineLayer(t, (ClockManager) clock));
        if (dimension.hasSkyLight() && !dimension.hasCeiling() && !name.equals("minecraft:the_end"))
          WeatherAttributes.addBuiltinLayers(builder, weather);
        var system = builder.build();
        var row = new JsonObject();
        row.addProperty("dimension", name);
        row.addProperty("biome", biome.key().identifier().toString());
        row.addProperty("time", time);
        row.addProperty("rain", Float.floatToRawIntBits(rain));
        row.addProperty("thunder", Float.floatToRawIntBits(thunder));
        var values = new JsonObject();
        for (var attribute : attributes()) values.add(id(attribute), value(attribute, system));
        row.add("values", values);
        rows.add(row);
      }
    }
    var out = new JsonObject();
    out.add("rows", rows);
    return out;
  }

  static <T> void biome(EnvironmentAttributeSystem.Builder builder, EnvironmentAttribute<T> attribute, Biome biome) {
    builder.addPositionalLayer(attribute, (base, pos, weights) -> biome.getAttributes().applyModifier(attribute, base));
  }

  static <T> JsonElement value(EnvironmentAttribute<T> attribute, EnvironmentAttributeSystem system) {
    T value = attribute.isPositional() ? system.getValue(attribute, Vec3.ZERO) : system.getDimensionValue(attribute);
    var bits = new JsonArray();
    if (value instanceof Float f) return new JsonPrimitive(Float.floatToRawIntBits(f));
    if (value instanceof Vector3fc v)
      for (float f : new float[] {v.x(), v.y(), v.z()}) bits.add(Float.floatToRawIntBits(f));
    else if (value instanceof Vector4fc v)
      for (float f : new float[] {v.x(), v.y(), v.z(), v.w()}) bits.add(Float.floatToRawIntBits(f));
    else return json(attribute.type().valueCodec(), value);
    return bits;
  }
}
