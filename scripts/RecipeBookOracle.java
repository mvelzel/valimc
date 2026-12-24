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
import net.minecraft.stats.RecipeBookSettings;
import net.minecraft.world.flag.FeatureFlags;
import net.minecraft.world.inventory.RecipeBookType;
import net.minecraft.world.item.crafting.*;
import net.minecraft.world.item.crafting.display.*;

/**
 * The recipe book's packets as vanilla writes them (VMC-052c, VMC-033i): of
 * single recipes, of all a player can learn, the ghost of every display and
 * the book's settings.
 *
 *     RecipeBookOracle OUT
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

  static HolderLookup.Provider initial;

  /** Vanilla's reloadable registries with their tags, as the server holds them. */
  static HolderLookup.Provider load() throws Exception {
    initial = MiningToolOracle.initialize();
    var lookup = load(List.of(ServerPacksSource.createVanillaPackSource().fullResources()), RegistryDataLoader.RELOADABLE_REGISTRIES);
    registries = NetworkRegistries.load(lookup);
    return lookup;
  }

  /** The registries of `kinds` out of `packs`, the lowest first, with the packs' tags; after `load()`. */
  static HolderLookup.Provider load(List<PackResources> packs, List<RegistryDataLoader.RegistryData<?>> kinds) throws Exception {
    try (var resources = new MultiPackResourceManager(PackType.SERVER_DATA, packs)) {
      var access = RegistryAccess.fromRegistryOfRegistries(BuiltInRegistries.REGISTRY).freeze();
      var pending = TagLoader.loadTagsForExistingRegistries(resources, access);
      var statics = TagLoader.buildUpdatedLookups(access, pending);
      var staticKeys = statics.stream().map(r -> r.key()).collect(Collectors.toSet());
      var base = HolderLookup.Provider.create(Stream.concat(initial.listRegistries().filter(r -> !staticKeys.contains(r.key())), statics.stream()));
      var loaded = RegistryDataLoader.load(resources, base.listRegistries().toList(), kinds, Runnable::run).join();
      var keys = loaded.listRegistryKeys().collect(Collectors.toSet());
      for (var tags : pending) tags.apply();
      return HolderLookup.Provider.create(Stream.concat(base.listRegistries().filter(r -> !keys.contains(r.key())), loaded.listRegistries()));
    }
  }

  static List<Row> rows(RecipeManager manager) {
    var rows = new ArrayList<Row>();
    for (var holder : manager.getLearnableRecipes()) {
      var displays = new ArrayList<RecipeDisplayEntry>();
      manager.listDisplaysForRecipe(holder.id(), displays::add);
      rows.add(new Row(holder.id().identifier().toString(), holder.value().showNotification(), displays));
    }
    return rows;
  }

  static JsonArray settings() {
    var list = new JsonArray();
    for (int bits = 0; bits < 256; bits++) {
      var settings = new RecipeBookSettings();
      var states = new JsonArray();
      for (var type : RecipeBookType.values()) {
        int pair = bits >> 2 * type.ordinal() & 3;
        settings.setOpen(type, (pair & 1) != 0);
        settings.setFiltering(type, (pair & 2) != 0);
        states.add(pair);
      }
      var row = new JsonArray();
      row.add(states);
      row.add(hex(ClientboundRecipeBookSettingsPacket.STREAM_CODEC, new ClientboundRecipeBookSettingsPacket(settings)));
      list.add(row);
    }
    return list;
  }

  public static void main(String[] args) throws Exception {
    var lookup = load();
    var manager = new RecipeManager(lookup);
    manager.finalizeRecipeLoading(FeatureFlags.VANILLA_SET);
    var rows = rows(manager);
    var out = new JsonObject();
    var codec = ClientboundRecipeBookAddPacket.STREAM_CODEC;
    var single = new JsonArray();
    for (int i = 0; i < rows.size(); i += 7) {
      var row = rows.get(i);
      var o = new JsonObject();
      o.addProperty("recipe", row.name);
      o.addProperty("learned", hex(codec, new ClientboundRecipeBookAddPacket(row.entries(true), false)));
      single.add(o);
    }
    out.add("single", single);
    var all = rows.stream().flatMap(r -> r.entries(true).stream()).toList();
    var known = rows.stream().flatMap(r -> r.entries(false).stream()).toList();
    out.addProperty("learned", hex(codec, new ClientboundRecipeBookAddPacket(all, false)));
    out.addProperty("known", hex(codec, new ClientboundRecipeBookAddPacket(known, true)));
    out.addProperty("empty", hex(codec, new ClientboundRecipeBookAddPacket(List.of(), true)));
    var ghosts = new JsonArray();
    for (int number = 0; number < all.size(); number++) {
      var display = manager.getRecipeFromDisplay(new RecipeDisplayId(number)).display().display();
      ghosts.add(hex(ClientboundPlaceGhostRecipePacket.STREAM_CODEC, new ClientboundPlaceGhostRecipePacket(number % 128, display)));
    }
    out.add("ghosts", ghosts);
    out.add("settings", settings());
    Files.writeString(Path.of(args[0]), new Gson().toJson(out));
    System.out.println("PASS: " + rows.size() + " recipes in vanilla's recipe book, " + ghosts.size() + " ghosts and " + 256 + " settings");
  }
}
