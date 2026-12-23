import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.nbt.*;
import net.minecraft.network.protocol.game.*;
import net.minecraft.world.entity.*;

/**
 * Displays, interactions and markers (VMC-051c3), `cases OUT`: entity data
 * loaded into a fresh one and saved again, the packet a client gets of it and
 * its box (`saves`), and transformations given as matrices (`matrices`).
 */
public class DisplayOracle {
  static final String[] SHARED = {
    "", "transformation:{translation:[1f,2f,-3.5f],left_rotation:[0f,0f,0f,1f],scale:[2f,1f,.5f],right_rotation:[0f,0f,0f,1f]}",
    "transformation:{translation:[1,2,3],left_rotation:[1,2,3,4],scale:[1d,1d,1d],right_rotation:{angle:1.5f,axis:[1f,1f,0f]}}",
    "transformation:{translation:[.1d,.2d,.3d],left_rotation:{angle:-4.2f,axis:[0f,3f,0f]},scale:[-1f,0f,1f],right_rotation:[.5f,.5f,-.5f,.5f]}",
    "transformation:[1f,0f,0f,0f,0f,1f,0f,0f,0f,0f,1f,0f,0f,0f,0f,1f]", "transformation:[1f,2f,3f]", "transformation:{scale:[1f,1f,1f]}", "transformation:{translation:[1f,2f],left_rotation:[0f,0f,0f,1f],scale:[2f,1f,.5f],right_rotation:[0f,0f,0f,1f]}",
    "transformation:[1f,0f,0f,1f,0f,1f,0f,2f,0f,0f,1f,3f,0f,0f,0f,2f]", "transformation:[0f,-1f,0f,.5f,1f,0f,0f,0f,0f,0f,1f,0f,0f,0f,0f,1f]",
    "transformation:{translation:[0f,0f,0f],left_rotation:[0f,0f,0f,0f],scale:[1f,1f,1f],right_rotation:[0f,0f,0f,1f]}",
    "interpolation_duration:20,start_interpolation:5", "start_interpolation:-1,interpolation_duration:-3", "start_interpolation:0", "interpolation_duration:2.9d", "start_interpolation:7b",
    "teleport_duration:5", "teleport_duration:60", "teleport_duration:-1", "billboard:\"center\"", "billboard:\"vertical\"", "billboard:\"horizontal\"", "billboard:\"fixed\"", "billboard:\"none\"", "billboard:3",
    "view_range:.3f,shadow_radius:1.1d,shadow_strength:0f,width:2,height:3.3f", "glow_color_override:16711680", "glow_color_override:-1", "glow_color_override:0",
    "brightness:{sky:15,block:0}", "brightness:{sky:3,block:12}", "brightness:{sky:16,block:12}", "brightness:{sky:3}", "brightness:{sky:0,block:0}", "Glowing:1b,Tags:[\"a\",\"b\"],CustomName:\"Mine\",Rotation:[45f,-20f]"
  };
  static final Map<String, String[]> OWN = Map.of(
    "minecraft:block_display", new String[]{"", "block_state:{Name:\"minecraft:stone\"}", "block_state:{Name:\"minecraft:oak_stairs\",Properties:{facing:\"west\",half:\"top\"}}", "block_state:{Name:\"minecraft:nothing\"}", "block_state:3"},
    "minecraft:item_display", new String[]{"", "item:{id:\"minecraft:diamond\",count:3}", "item:{id:\"minecraft:iron_sword\",components:{\"minecraft:damage\":5}},item_display:\"thirdperson_lefthand\"", "item_display:\"none\"", "item_display:\"thirdperson_righthand\"",
      "item_display:\"firstperson_lefthand\"", "item_display:\"firstperson_righthand\"", "item_display:\"head\"", "item_display:\"gui\"", "item_display:\"ground\"", "item_display:\"fixed\"", "item_display:\"on_shelf\"", "item_display:\"hand\"", "item:{id:\"minecraft:nothing\"}"},
    "minecraft:text_display", new String[]{"", "text:\"Hello\"", "text:{text:\"Red\",color:\"red\",bold:1b}", "line_width:50,background:-1,text_opacity:-100b", "text_opacity:200,background:0", "shadow:1b", "see_through:1b", "default_background:1b", "shadow:1b,see_through:1b,default_background:1b,alignment:\"right\"",
      "alignment:\"left\"", "alignment:\"center\"", "alignment:\"middle\"", "text:{nothing:1b}", "text:{translate:\"block.minecraft.stone\"}"},
    "minecraft:interaction", new String[]{"", "width:2f", "height:.5f", "width:.7d,height:3,response:1b", "width:0f,height:0f", "attack:{player:[I;1,2,3,4],timestamp:77L}", "interaction:{player:[I;-1,2,-3,4],timestamp:5}", "attack:{player:[I;1,2,3,4]}", "attack:{player:[I;1,2,3,4],timestamp:77L},interaction:{player:[I;1,2,3,4],timestamp:78L},response:0b"},
    "minecraft:marker", new String[]{"", "data:{a:1,b:[1,2]}", "data:{}", "Tags:[\"a\"]", "Rotation:[12f,30f]"});

  static JsonObject run(String type, CompoundTag tag) throws Exception {
    tag.put("Pos", SpawnEggOracle.list(DoubleTag.valueOf(5.25), DoubleTag.valueOf(70.5), DoubleTag.valueOf(-8.75)));
    var e = net.minecraft.core.registries.BuiltInRegistries.ENTITY_TYPE.getValue(net.minecraft.resources.Identifier.parse(type)).create(HangingOracle.level, EntitySpawnReason.COMMAND);
    e.setId(300); HangingOracle.load(e, tag); e.setUUID(new UUID(3, 4));
    var o = new JsonObject(); o.addProperty("type", type); o.addProperty("data", HangingOracle.hex(tag)); o.addProperty("save", HangingOracle.hex(HangingOracle.saved(e)));
    var values = e.getEntityData().getNonDefaultValues(); var meta = HangingOracle.buffer();
    ClientboundSetEntityDataPacket.STREAM_CODEC.encode(meta, new ClientboundSetEntityDataPacket(300, values == null ? List.of() : values));
    o.addProperty("metadata", HangingOracle.hex(meta)); o.add("box", HangingOracle.box(e.getBoundingBox())); o.addProperty("eye", e.getEyeHeight());
    return o;
  }

  static CompoundTag parse(String... parts) throws Exception {
    return TagParser.parseCompoundFully("{" + String.join(",", Arrays.stream(parts).filter(p -> !p.isEmpty()).toList()) + "}");
  }

  static JsonArray saves() throws Exception {
    var out = new JsonArray();
    for (var type : new TreeSet<>(OWN.keySet())) {
      for (var own : OWN.get(type)) out.add(run(type, parse(own)));
      if (type.endsWith("_display")) for (int i = 0; i < SHARED.length; i++) out.add(run(type, parse(SHARED[i], OWN.get(type)[i % OWN.get(type).length])));
    }
    return out;
  }

  static JsonArray matrices() throws Exception {
    var out = new JsonArray(); var pick = new Random(5133);
    for (int n = 0; n < 3000; n++) {
      var list = new ListTag();
      for (int i = 0; i < 16; i++) {
        float v = switch (n % 4) {
          case 0 -> (float) pick.nextGaussian();
          case 1 -> pick.nextInt(5) - 2;
          case 2 -> i % 5 == 0 ? pick.nextFloat() * 4 - 2 : i % 4 == 3 ? pick.nextFloat() : 0;
          default -> (float) (pick.nextGaussian() * Math.pow(10, pick.nextInt(5) - 2));
        };
        if (i >= 12) v = i == 15 ? (n % 7 == 0 ? 2 : 1) : (n % 11 == 0 ? v : 0);
        list.add(FloatTag.valueOf(v));
      }
      var tag = new CompoundTag(); tag.put("transformation", list); out.add(run("minecraft:block_display", tag));
    }
    return out;
  }

  public static void main(String[] args) throws Exception {
    HangingOracle.boot();
    var out = new JsonObject(); out.add("saves", saves()); out.add("matrices", matrices());
    Files.writeString(Path.of(args[1]), new GsonBuilder().disableHtmlEscaping().serializeNulls().create().toJson(out) + "\n");
    System.out.println("PASS: " + args[0]);
  }
}
