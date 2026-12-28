import com.google.gson.*;
import com.mojang.serialization.JsonOps;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.registries.*;
import net.minecraft.world.item.crafting.*;

/**
 * Every recipe of vanilla's own pack as its data form, in the order vanilla
 * registers them, and what each item leaves behind when it is crafted with
 * (VMC-033i).
 *
 *     RecipesOracle OUT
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
      row.add(net.minecraft.util.CommonColors.TEXTURE_TINT_COLORS.pick(color) & 0xFFFFFF);
      row.add(net.minecraft.world.item.component.FireworkExplosion.defaultFireworkTint(color));
      dyes.add(color.getSerializedName(), row);
    }
    var names = new ArrayList<>(recipes.keySet());
    if (!names.equals(names.stream().sorted().toList())) throw new AssertionError("Recipes are not in the order of their names");
    var out = new JsonObject();
    out.addProperty("version", Pin.VERSION);
    out.addProperty("data_version", Pin.DATA_VERSION);
    out.addProperty("server_sha1", Pin.SERVER_SHA1);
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
    System.out.println("PASS: " + recipes.size() + " recipes and " + remainders.size() + " crafting remainders.");
  }
}
