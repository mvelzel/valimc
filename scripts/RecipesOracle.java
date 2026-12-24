import com.google.gson.*;
import com.mojang.serialization.JsonOps;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.registries.*;
import net.minecraft.server.packs.PackType;
import net.minecraft.server.packs.repository.ServerPacksSource;
import net.minecraft.server.packs.resources.MultiPackResourceManager;
import net.minecraft.world.item.crafting.*;

/**
 * Every recipe of vanilla's own pack as its data form, in the order vanilla
 * registers them, and what each item leaves behind when it is crafted with
 * (VMC-033i); and vanilla's item tags as its pack writes them (VMC-008a).
 *
 *     RecipesOracle OUT TAGS
 */
public class RecipesOracle {
  public static void main(String[] args) throws Exception {
    var lookup = RecipeBookOracle.load();
    var ops = lookup.createSerializationContext(JsonOps.INSTANCE);
    var recipes = new JsonObject();
    for (var holder : new RecipeManager(lookup).getRecipes())
      recipes.add(holder.id().identifier().toString(), Recipe.DIRECT_CODEC.encodeStart(ops, holder.value()).getOrThrow());
    var remainders = new JsonObject();
    for (var item : BuiltInRegistries.ITEM) {
      var remainder = item.getCraftingRemainder();
      if (remainder == null) continue;
      if (remainder.count() != 1 || !remainder.components().isEmpty()) throw new AssertionError("A remainder is more than an item: " + item);
      remainders.addProperty(BuiltInRegistries.ITEM.getKey(item).toString(), BuiltInRegistries.ITEM.getKey(remainder.item().value()).toString());
    }
    // What each dye gives cloth and a firework.
    var dyes = new JsonObject();
    for (var color : net.minecraft.world.item.DyeColor.values()) {
      var row = new JsonArray();
      row.add(color.getTextureDiffuseColor() & 0xFFFFFF);
      row.add(color.getFireworkColor());
      dyes.add(color.getSerializedName(), row);
    }
    var names = new ArrayList<>(recipes.keySet());
    if (!names.equals(names.stream().sorted().toList())) throw new AssertionError("Recipes are not in the order of their names");
    var out = new JsonObject();
    out.addProperty("version", "26.3");
    out.addProperty("data_version", 5023);
    out.addProperty("server_sha1", "33680f5f2ac32864d6d7cf5e56a705fdb3e05f4c");
    out.add("remainders", remainders);
    out.add("dyes", dyes);
    out.add("recipes", recipes);
    // One recipe a line, so that a change shows as one.
    var text = new StringBuilder("{");
    for (var entry : out.entrySet()) {
      if (text.length() > 1) text.append(",\n");
      text.append(new JsonPrimitive(entry.getKey())).append(":");
      if (entry.getKey().equals("recipes")) {
        text.append("{");
        var separator = "\n";
        for (var recipe : recipes.entrySet()) {
          text.append(separator).append(new JsonPrimitive(recipe.getKey())).append(":").append(recipe.getValue());
          separator = ",\n";
        }
        text.append("\n}");
      } else text.append(entry.getValue());
    }
    Files.writeString(Path.of(args[0]), text.append("}\n"));
    var tags = new TreeMap<String, JsonElement>();
    var vanilla = new MultiPackResourceManager(PackType.SERVER_DATA, List.of(ServerPacksSource.createVanillaPackSource().fullResources()));
    for (var file : vanilla.listResources("tags/item", id -> true).entrySet())
      try (var reader = file.getValue().openAsReader()) {
        var form = JsonParser.parseReader(reader).getAsJsonObject();
        if (!form.keySet().equals(Set.of("values"))) throw new AssertionError(file.getKey() + " says more than its values");
        tags.put(file.getKey().withPath(path -> path.replaceAll("^tags/item/|\\.json$", "")).toString(), form.get("values"));
      }
    text = new StringBuilder("{\"version\":\"26.3\",\n\"data_version\":5023,\n\"server_sha1\":\"33680f5f2ac32864d6d7cf5e56a705fdb3e05f4c\",\n\"tags\":{");
    var separator = "\n";
    for (var tag : tags.entrySet()) {
      text.append(separator).append(new JsonPrimitive(tag.getKey())).append(":").append(tag.getValue());
      separator = ",\n";
    }
    Files.writeString(Path.of(args[1]), text.append("\n}}\n"));
    if (tags.isEmpty()) throw new AssertionError("No item tags");
    System.out.println("PASS: " + tags.size() + " item tags, " + recipes.size() + " recipes and " + remainders.size() + " crafting remainders.");
  }
}
