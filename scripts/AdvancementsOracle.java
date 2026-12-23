import com.google.gson.*;
import com.mojang.serialization.JsonOps;
import io.netty.buffer.Unpooled;
import java.nio.file.*;
import java.util.*;
import net.minecraft.advancements.*;
import net.minecraft.core.*;
import net.minecraft.core.registries.Registries;
import net.minecraft.network.RegistryFriendlyByteBuf;
import net.minecraft.network.chat.*;
import net.minecraft.network.protocol.game.ClientboundUpdateAdvancementsPacket;
import net.minecraft.server.ServerAdvancementManager;

/**
 * Advancements (VMC-052c) from vanilla's own registries.
 *
 *     AdvancementsOracle facts OUT
 *
 * Each advancement by id: its criteria as data, requirements, rewards, its
 * texts, and its entry in an update packet: network form and place on the
 * screen. Vanilla lays children out in the order of an identity hash,
 * which differs from run to run; here they go by id.
 */
public class AdvancementsOracle {
  static HolderLookup.Provider lookup;

  /** The manager, whose tree has its children by id. */
  static ServerAdvancementManager manager() throws Exception {
    lookup = RecipeBookOracle.load();
    var manager = new ServerAdvancementManager(lookup);
    var children = AdvancementNode.class.getDeclaredField("children");
    children.setAccessible(true);
    var order = Comparator.comparing((AdvancementNode n) -> n.holder().id().toString());
    for (var node : manager.tree().nodes()) {
      var sorted = new ArrayList<AdvancementNode>();
      node.children().forEach(sorted::add);
      sorted.sort(order);
      children.set(node, new LinkedHashSet<>(sorted));
    }
    manager.tree().repositionNodes();
    return manager;
  }

  static List<AdvancementHolder> sorted(ServerAdvancementManager manager) {
    var all = new ArrayList<>(manager.getAllAdvancements());
    all.sort(Comparator.comparing(h -> h.id().toString()));
    return all;
  }

  static JsonElement text(Component component) {
    return ComponentSerialization.CODEC.encodeStart(lookup.createSerializationContext(JsonOps.INSTANCE), component).getOrThrow();
  }

  /** With object keys in order: vanilla's maps have none of their own. */
  static JsonElement ordered(JsonElement value) {
    if (value instanceof JsonArray array) {
      var out = new JsonArray();
      array.forEach(e -> out.add(ordered(e)));
      return out;
    }
    if (!(value instanceof JsonObject object)) return value;
    var out = new JsonObject();
    new TreeMap<>(object.asMap()).forEach((key, e) -> out.add(key, ordered(e)));
    return out;
  }

  static void facts(String out) throws Exception {
    var manager = manager();
    var list = new JsonArray();
    for (var holder : sorted(manager)) {
      var advancement = holder.value();
      var data = Advancement.CODEC.encodeStart(lookup.createSerializationContext(JsonOps.INSTANCE), advancement).getOrThrow().getAsJsonObject();
      var row = new JsonObject();
      row.addProperty("id", holder.id().toString());
      row.addProperty("parent", advancement.parent().map(Object::toString).orElse(null));
      row.add("criteria", data.get("criteria"));
      row.add("requirements", data.get("requirements"));
      row.add("rewards", data.get("rewards"));
      advancement.display().ifPresent(display -> {
        row.addProperty("type", display.type().getSerializedName());
        row.addProperty("announce", display.announceToChat());
        row.addProperty("hidden", display.hidden());
        row.add("title", text(display.title()));
        row.add("description", text(display.description()));
      });
      var buffer = new RegistryFriendlyByteBuf(Unpooled.buffer(), RecipeBookOracle.registries);
      ClientboundUpdateAdvancementsPacket.PositionedAdvancement.STREAM_CODEC.encode(buffer, ClientboundUpdateAdvancementsPacket.PositionedAdvancement.fromNode(manager.tree().get(holder)));
      var bytes = new byte[buffer.readableBytes()];
      buffer.readBytes(bytes);
      row.addProperty("entry", Base64.getEncoder().encodeToString(bytes));
      list.add(row);
    }
    var facts = new JsonObject();
    facts.addProperty("version", "26.3");
    facts.addProperty("server_sha1", "33680f5f2ac32864d6d7cf5e56a705fdb3e05f4c");
    facts.add("advancements", list);
    Files.writeString(Path.of(out), new GsonBuilder().disableHtmlEscaping().create().toJson(ordered(facts)) + "\n");
    System.out.println("PASS: " + list.size() + " advancements of vanilla's registries.");
  }

  public static void main(String[] args) throws Exception {
    facts(args[1]);
  }
}
