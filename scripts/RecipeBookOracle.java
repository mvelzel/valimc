import com.google.gson.*;
import io.netty.buffer.Unpooled;
import java.nio.file.*;
import java.util.*;
import java.util.stream.*;
import net.minecraft.core.*;
import net.minecraft.core.registries.*;
import net.minecraft.network.RegistryFriendlyByteBuf;
import net.minecraft.network.protocol.game.*;
import net.minecraft.resources.RegistryDataLoader;
import net.minecraft.server.packs.*;
import net.minecraft.server.packs.repository.ServerPacksSource;
import net.minecraft.server.packs.resources.*;
import net.minecraft.tags.TagLoader;
import net.minecraft.world.flag.FeatureFlags;
import net.minecraft.world.item.crafting.*;
import net.minecraft.world.item.crafting.display.*;

/**
 * What the recipe book shows of each recipe a player can learn (VMC-052c):
 * every recipe that is not special, by name, its display entries as the
 * client reads them (without the flags) and whether learning it gives a
 * toast. The display ids count up in that order, as vanilla numbers the
 * recipes in the order it loaded them.
 *
 *     RecipeBookOracle facts OUT
 *     RecipeBookOracle packets OUT   whole packets of single recipes and of all
 */
public class RecipeBookOracle {
  static RegistryAccess.Frozen registries;

  record Row(String name, boolean notification, List<RecipeDisplayEntry> displays) {
    List<ClientboundRecipeBookAddPacket.Entry> entries(boolean learned) {
      return displays.stream().map(d -> new ClientboundRecipeBookAddPacket.Entry(d, learned && notification, learned)).toList();
    }
  }

  static <T> String hex(net.minecraft.network.codec.StreamCodec<? super RegistryFriendlyByteBuf, T> codec, T value) {
    var buffer = new RegistryFriendlyByteBuf(Unpooled.buffer(), registries);
    codec.encode(buffer, value);
    var bytes = new byte[buffer.readableBytes()];
    buffer.readBytes(bytes);
    buffer.release();
    return HexFormat.of().formatHex(bytes);
  }

  /** Vanilla's reloadable registries with their tags, as the server holds them. */
  static HolderLookup.Provider load() throws Exception {
    var initial = MiningToolOracle.initialize();
    registries = RegistryAccess.fromRegistryOfRegistries(BuiltInRegistries.REGISTRY).freeze();
    try (var resources = new MultiPackResourceManager(PackType.SERVER_DATA, List.of(ServerPacksSource.createVanillaPackSource().fullResources()))) {
      var pending = TagLoader.loadTagsForExistingRegistries(resources, registries);
      var statics = TagLoader.buildUpdatedLookups(registries, pending);
      var staticKeys = statics.stream().map(r -> r.key()).collect(Collectors.toSet());
      var base = HolderLookup.Provider.create(Stream.concat(initial.listRegistries().filter(r -> !staticKeys.contains(r.key())), statics.stream()));
      var loaded = RegistryDataLoader.load(resources, base.listRegistries().toList(), RegistryDataLoader.RELOADABLE_REGISTRIES, Runnable::run).join();
      var keys = loaded.listRegistryKeys().collect(Collectors.toSet());
      for (var tags : pending) tags.apply();
      var lookup = HolderLookup.Provider.create(Stream.concat(base.listRegistries().filter(r -> !keys.contains(r.key())), loaded.listRegistries()));
      registries = NetworkRegistries.load(lookup);
      return lookup;
    }
  }

  static List<Row> rows(HolderLookup.Provider lookup) {
    var recipes = new TreeMap<String, Recipe<?>>();
    for (var holder : new RecipeManager(lookup).getRecipes()) recipes.put(holder.id().identifier().toString(), holder.value());
    var groups = new HashMap<String, Integer>();
    var rows = new ArrayList<Row>();
    int id = 0;
    for (var entry : recipes.entrySet()) {
      var recipe = entry.getValue();
      if (recipe.isSpecial()) continue;
      var group = recipe.group().isEmpty() ? OptionalInt.empty() : OptionalInt.of(groups.computeIfAbsent(recipe.group(), k -> groups.size()));
      var displays = new ArrayList<RecipeDisplayEntry>();
      for (var display : recipe.display())
        if (display.isEnabled(FeatureFlags.VANILLA_SET))
          displays.add(new RecipeDisplayEntry(new RecipeDisplayId(id++), display, group, recipe.recipeBookCategory(), Optional.of(recipe.placementInfo().ingredients())));
      rows.add(new Row(entry.getKey(), recipe.showNotification(), displays));
    }
    return rows;
  }

  public static void main(String[] args) throws Exception {
    var rows = rows(load());
    var out = new JsonObject();
    out.addProperty("version", "26.3");
    out.addProperty("server_sha1", "33680f5f2ac32864d6d7cf5e56a705fdb3e05f4c");
    var list = new JsonArray();
    if (args[0].equals("facts")) {
      for (var row : rows) {
        var o = new JsonObject();
        o.addProperty("recipe", row.name);
        o.addProperty("notification", row.notification);
        var displays = new JsonArray();
        for (var d : row.displays) displays.add(hex(RecipeDisplayEntry.STREAM_CODEC, d));
        o.add("displays", displays);
        list.add(o);
      }
      out.add("recipes", list);
    } else {
      var codec = ClientboundRecipeBookAddPacket.STREAM_CODEC;
      for (int i = 0; i < rows.size(); i += 7) {
        var row = rows.get(i);
        var o = new JsonObject();
        o.addProperty("recipe", row.name);
        o.addProperty("learned", hex(codec, new ClientboundRecipeBookAddPacket(row.entries(true), false)));
        list.add(o);
      }
      out.add("single", list);
      var all = rows.stream().flatMap(r -> r.entries(true).stream()).toList();
      var known = rows.stream().flatMap(r -> r.entries(false).stream()).toList();
      out.addProperty("learned", hex(codec, new ClientboundRecipeBookAddPacket(all, false)));
      out.addProperty("known", hex(codec, new ClientboundRecipeBookAddPacket(known, true)));
      out.addProperty("empty", hex(codec, new ClientboundRecipeBookAddPacket(List.of(), true)));
    }
    Files.writeString(Path.of(args[1]), new GsonBuilder().disableHtmlEscaping().create().toJson(out) + "\n");
    System.out.println("PASS: " + rows.size() + " recipes in vanilla's recipe book, " + args[0]);
  }
}
