import com.google.gson.*;
import java.io.*;
import java.nio.file.*;
import java.util.*;
import java.util.jar.JarFile;
import net.minecraft.SharedConstants;
import net.minecraft.core.BlockPos;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.nbt.*;
import net.minecraft.server.Bootstrap;
import net.minecraft.util.datafix.DataFixTypes;
import net.minecraft.util.datafix.DataFixers;
import net.minecraft.world.level.EmptyBlockGetter;
import net.minecraft.world.level.block.Block;
import net.minecraft.world.level.levelgen.structure.templatesystem.StructureTemplate;

/**
 * Structure files as `StructureTemplate` reads and writes them (VMC-054c).
 *
 * <p>`OUT`: every template of the pinned jar as it is there (upgraded where it is older than
 * ValiMC reads) and as vanilla saves it again after loading it; one made up whose blocks are in
 * another order; the states a template lists as full blocks; and structures of 1.21.5 and 1.21.11 as
 * `DataFixTypes.STRUCTURE` upgrades them. Compounds are gzipped NBT in base64.
 */
public class StructureFileOracle {
  // `Storage.DataFix.oldest/1` of a structure, and of a world.
  static final int OLDEST = 4325;
  static final int WORLD = 4671;

  public static void main(String[] args) throws Exception {
    SharedConstants.tryDetectVersion();
    Bootstrap.bootStrap();
    var target = SharedConstants.getCurrentVersion().dataVersion().version();
    var templates = new JsonArray();
    var jar = Path.of(StructureTemplate.class.getProtectionDomain().getCodeSource().getLocation().toURI());
    int older = 0, palettes = 0;
    try (var file = new JarFile(jar.toFile())) {
      for (var entry : Collections.list(file.entries())) {
        var name = entry.getName();
        if (!name.startsWith("data/minecraft/structure/") || !name.endsWith(".nbt")) continue;
        CompoundTag tag;
        try (var in = file.getInputStream(entry)) { tag = NbtIo.readCompressed(in, NbtAccounter.unlimitedHeap()); }
        int version = NbtUtils.getDataVersion(tag, 500);
        var upgraded = DataFixTypes.STRUCTURE.updateToCurrentVersion(DataFixers.getDataFixer(), tag.copy(), version);
        if (version < OLDEST) {
          older++;
          tag = NbtUtils.addDataVersion(upgraded.copy(), target);
        }
        if (upgraded.contains("palettes")) palettes++;
        templates.add(row(name, tag, saved(upgraded)));
      }
    }
    if (templates.size() < 1000 || palettes == 0) throw new AssertionError("too few templates: " + templates.size());
    var mixed = TagParser.parseCompoundFully("{DataVersion:" + target + ",size:[2,3,2],entities:[],palette:[{id:'minecraft:oak_stairs',"
        + "properties:{facing:'east',half:'top'}},{id:'stone'},{id:'minecraft:chest'},{id:'minecraft:nothing'},{id:'minecraft:scaffolding'}],"
        + "blocks:[{pos:[1,2,1],state:0},{pos:[0,0,1],state:2,nbt:{id:'minecraft:chest',Items:[]}},{pos:[0,2,0],state:1},{pos:[0,0,0],state:1},"
        + "{pos:[1,0,0],state:3},{pos:[1,1,0],state:4},{pos:[0,1,0],state:9}]}");
    templates.add(row("mixed", mixed, saved(mixed)));

    var full = new StringBuilder();
    for (var state : Block.BLOCK_STATE_REGISTRY)
      full.append(!state.getBlock().hasDynamicShape() && state.isCollisionShapeFullBlock(EmptyBlockGetter.INSTANCE, BlockPos.ZERO) ? '1' : '0');

    var upgrades = new JsonArray();
    for (var c : List.of(
        "{palette:[{Name:'minecraft:stone'},{Name:'minecraft:oak_stairs',Properties:{facing:'east'}}],blocks:[{pos:[0,0,0],state:0},"
            + "{pos:[1,0,0],state:1,nbt:{id:'minecraft:sign'}},{pos:[1,1,0],state:1,nbt:{id:'minecraft:bed'}},"
            + "{pos:[1,1,0],state:1,nbt:{id:'minecraft:decorated_pot',sherds:['minecraft:brick','minecraft:angler_pottery_sherd']}},"
            + "{pos:[1,1,0],state:1,nbt:{id:'minecraft:chest',Items:[{Slot:0b,id:'minecraft:decorated_pot',count:1,components:{'minecraft:pot_decorations':"
            + "['minecraft:brick','minecraft:angler_pottery_sherd']}}]}}],entities:[]}",
        "{palettes:[[{Name:'minecraft:stone'},{Name:'minecraft:oak_log',Properties:{axis:'x'}}],[{Name:'minecraft:dirt'},{Name:'minecraft:stone'}]],"
            + "blocks:[{pos:[0,0,0],state:0},{pos:[1,0,0],state:1}],entities:[{pos:[0.5d,0d,0.5d],blockPos:[0,0,0],nbt:{id:'minecraft:villager'}},"
            + "{pos:[0.5d,0d,0.5d],blockPos:[0,0,0],nbt:{id:'minecraft:falling_block',BlockState:{Name:'minecraft:sand'}}}]}",
        "{palette:[{Name:'minecraft:chain',Properties:{axis:'x'}},{Name:'minecraft:chest'},{Name:'minecraft:chain_command_block'}],blocks:["
            + "{pos:[0,0,0],state:0},{pos:[1,1,0],state:2},{pos:[1,0,0],state:1,nbt:{id:'minecraft:chest',Items:[{Slot:0b,id:'minecraft:chain',count:3},"
            + "{Slot:1b,id:'chain',count:3},{Slot:2b,id:'minecraft:apple',count:1,components:{'minecraft:consumable':{animation:'spear'},"
            + "'minecraft:custom_data':{animation:'spear',id:'minecraft:chain'}}},"
            + "{Slot:3b,id:'minecraft:bread',count:1,components:{'minecraft:consumable':{animation:'eat'}}}]}}],entities:["
            + "{pos:[0.5d,0d,0.5d],blockPos:[0,0,0],nbt:{id:'minecraft:falling_block',BlockState:{Name:'minecraft:chain'}}},"
            + "{pos:[0.5d,0d,0.5d],blockPos:[0,0,0],nbt:{id:'minecraft:item',Item:{id:'minecraft:chain',count:1}}}]}"))
      for (int version : new int[] {OLDEST, WORLD}) {
      // Vanilla writes every item with its namespace, which ValiMC leaves to its reader.
      var tag = TagParser.parseCompoundFully(version == WORLD ? c.replace("id:'chain'", "id:'minecraft:chain'") : c);
      tag.put("size", TagParser.parseCompoundFully("{s:[2,2,1]}").get("s"));
      tag.putInt("DataVersion", version);
      upgrades.add(row("upgrade " + upgrades.size(), tag, NbtUtils.addDataVersion(
          DataFixTypes.STRUCTURE.update(DataFixers.getDataFixer(), tag.copy(), version, target), target)));
    }

    var out = new JsonObject();
    out.add("templates", templates);
    out.addProperty("full", full.toString());
    out.add("upgrades", upgrades);
    Files.writeString(Path.of(args[0]), new Gson().toJson(out));
    System.out.println("PASS: vanilla saved " + templates.size() + " templates again (" + palettes + " of several palettes, "
        + older + " older than ValiMC reads) and upgraded " + upgrades.size());
  }

  static CompoundTag saved(CompoundTag tag) {
    var template = new StructureTemplate();
    template.load(BuiltInRegistries.BLOCK, tag.copy());
    return template.save(new CompoundTag());
  }

  static JsonObject row(String name, CompoundTag file, CompoundTag saved) throws IOException {
    var row = new JsonObject();
    row.addProperty("name", name);
    row.addProperty("file", encode(file));
    row.addProperty("saved", encode(saved));
    return row;
  }

  static String encode(CompoundTag tag) throws IOException {
    var bytes = new ByteArrayOutputStream();
    NbtIo.writeCompressed(tag, bytes);
    return Base64.getEncoder().encodeToString(bytes.toByteArray());
  }
}
