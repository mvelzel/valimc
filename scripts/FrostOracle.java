import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.world.entity.ai.attributes.Attributes;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.phys.Vec3;

/**
 * Mobs freezing in powder snow (`LivingEntity.aiStep`), in MobAiOracle's probe
 * level and trace format, with each one's frozen ticks and movement speed:
 * ones that freeze, one it hurts more, ones it does not touch, one in leather
 * boots, one that thaws, one between snow and fire, and the Freezing effect
 * alone, in the snow, on ones it does not touch and ending. `cases OUT` writes the
 * traces `check_mob_ai.exs` replays.
 */
public class FrostOracle {
  static class Snow extends MobAiOracle.Probe {
    void record(net.minecraft.world.entity.Mob m, JsonObject row) {
      var cold = new JsonArray(); cold.add(m.getTicksFrozen());
      cold.add(Float.floatToRawIntBits((float)m.getAttributeValue(Attributes.MOVEMENT_SPEED)));
      row.add("cold", cold);
    }
  }

  static Snow level; static JsonArray cases = new JsonArray();

  static void scene(String name, List<MobAiOracle.Block> blocks, int ticks, MobAiOracle.Spawn... spawns) throws Exception {
    cases.add(MobAiOracle.run(level, "frost_" + name, blocks, List.of(spawns), List.of(), List.of(), ticks));
  }

  static MobAiOracle.Spawn at(String type, double x, double y, double z, long seed, Map<String, Object> data) {
    return new MobAiOracle.Spawn("minecraft:" + type, new Vec3(x, y, z), 0, seed, data);
  }

  static void cases() throws Exception {
    BlockState stone = Blocks.STONE.defaultBlockState(), snow = Blocks.POWDER_SNOW.defaultBlockState();
    // A walled pit of powder snow two deep.
    var pit = MobAiOracle.scene(MobAiOracle.floor(61, 8, stone), MobAiOracle.box(-3, 62, -3, 3, 65, 3, stone), MobAiOracle.box(-2, 62, -2, 2, 63, 2, snow),
      MobAiOracle.box(-2, 64, -2, 2, 65, 2, Blocks.AIR.defaultBlockState()));
    long seed = 2003L;
    for (var type : List.of("cow", "zombie", "blaze", "stray", "skeleton", "polar_bear", "snow_golem", "spider", "chicken", "rabbit"))
      scene(type, pit, type.equals("cow") || type.equals("zombie") ? 400 : 260, at(type, .5, 62, .5, seed += 6, Map.of()));
    scene("fallen", pit, 220, at("pig", .5, 65.5, .5, 2101L, Map.of()));
    scene("boots", pit, 200, at("zombie", .5, 62, .5, 2111L, Map.of("feet", "minecraft:leather_boots")));
    // A single layer in a field: it wanders in and out.
    var field = new ArrayList<>(MobAiOracle.floor(63, 14, stone));
    for (int x = -14; x <= 14; x++) for (int z = -14; z <= 14; z++) if (Math.floorMod(x / 3 + z / 3, 2) == 0) field.add(new MobAiOracle.Block(x, 64, z, snow));
    scene("field", field, 900, at("pig", .5, 64, .5, 2121L, Map.of()), at("cow", 4.5, 64, -3.5, 2131L, Map.of()));
    // Fire beside the snow thaws at once.
    var fire = new ArrayList<>(MobAiOracle.floor(63, 14, Blocks.NETHERRACK.defaultBlockState()));
    for (int x = -14; x <= 14; x++) for (int z = -14; z <= 14; z++)
      fire.add(new MobAiOracle.Block(x, 64, z, Math.floorMod(x, 3) == 0 ? Blocks.FIRE.defaultBlockState() : snow));
    scene("fire", fire, 160, at("cow", 1.5, 64, .5, 2141L, Map.of()));
    // The Freezing effect (VMC-110e): alone, on what is hurt more or not at all, and running out.
    var floor = MobAiOracle.floor(63, 14, stone);
    for (var type : List.of("cow", "blaze", "zombie", "polar_bear", "sulfur_cube"))
      scene("effect_" + type, floor, 300, at(type, .5, 64, .5, 2151L, type.equals("sulfur_cube") ? Map.of("effect", "freezing*900*0", "size", 2) : Map.of("effect", "freezing*900*0")));
    scene("effect_ends", floor, 260, at("pig", .5, 64, .5, 2161L, Map.of("effect", "freezing*165*0")));
    scene("effect_boots", floor, 60, at("zombie_villager", .5, 64, .5, 2171L, Map.of("feet", "minecraft:leather_boots", "effect", "freezing*900*1")));
    scene("effect_snow", pit, 220, at("cow", .5, 62, .5, 2181L, Map.of("effect", "freezing*900*0")));
  }

  public static void main(String[] args) throws Exception {
    if (!args[0].equals("cases")) throw new IllegalArgumentException("usage: FrostOracle cases OUT.json");
    level = MobAiOracle.setup(Snow.class);
    cases();
    var out = new JsonObject(); out.addProperty("version", Pin.VERSION);
    out.addProperty("server_sha1", Pin.SERVER_SHA1); out.add("cases", cases);
    Files.writeString(java.nio.file.Path.of(args[1]), new GsonBuilder().disableHtmlEscaping().serializeNulls().create().toJson(out));
    for (var c : cases) {
      int most = 0; long health = 0;
      for (var t : c.getAsJsonObject().getAsJsonArray("ticks")) for (var m : t.getAsJsonArray()) {
        if (m.getAsJsonObject().get("cold") == null) continue;
        most = Math.max(most, m.getAsJsonObject().getAsJsonArray("cold").get(0).getAsInt());
        health = m.getAsJsonObject().get("health").getAsLong();
      }
      System.out.println(c.getAsJsonObject().get("name").getAsString() + " most " + most + " health " + Float.intBitsToFloat((int)health));
    }
    System.out.println("PASS: " + cases.size() + " vanilla frost traces");
  }
}
