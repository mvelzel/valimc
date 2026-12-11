import com.google.gson.*;
import java.io.*;
import java.nio.file.*;
import java.util.*;
import java.util.stream.*;
import net.minecraft.core.*;
import net.minecraft.core.component.DataComponents;
import net.minecraft.core.registries.*;
import net.minecraft.nbt.NbtIo;
import net.minecraft.network.chat.Component;
import net.minecraft.resources.*;
import net.minecraft.server.packs.*;
import net.minecraft.server.packs.repository.ServerPacksSource;
import net.minecraft.server.packs.resources.*;
import net.minecraft.tags.TagLoader;
import net.minecraft.world.item.*;
import net.minecraft.world.item.crafting.*;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.block.CampfireBlock;
import net.minecraft.world.level.block.entity.CampfireBlockEntity;
import net.minecraft.world.level.block.state.BlockState;

/**
 * Campfires as 26.3 gives them (VMC-032c6d). `facts OUT` writes every
 * `minecraft:campfire_cooking` selection (input item, result item and count,
 * cooking time) and the `CAMPFIRE_INPUT` property set. `tick OUT` runs a real
 * `CampfireBlockEntity` through scripts of `placeFood`, `cookTick` (lit) and
 * `cooldownTick` (unlit) and records, after each step, its slots, cooking
 * progress and totals, what it dropped, whether a placement took and the
 * network bytes of its update tag.
 */
public class CampfireOracle {
  static RecipeManager manager;
  static HolderLookup.Provider lookup;

  static void load() throws Exception {
    var initial = MiningToolOracle.initialize();
    var resources = new MultiPackResourceManager(PackType.SERVER_DATA, List.of(ServerPacksSource.createVanillaPackSource().fullResources()));
    var access = RegistryAccess.fromRegistryOfRegistries(BuiltInRegistries.REGISTRY);
    var pending = TagLoader.loadTagsForExistingRegistries(resources, access);
    var statics = TagLoader.buildUpdatedLookups(access, pending);
    var staticKeys = statics.stream().map(r -> r.key()).collect(Collectors.toSet());
    var base = HolderLookup.Provider.create(Stream.concat(initial.listRegistries().filter(r -> !staticKeys.contains(r.key())), statics.stream()));
    var loaded = RegistryDataLoader.load(resources, base.listRegistries().toList(), RegistryDataLoader.RELOADABLE_REGISTRIES, Runnable::run).join();
    var keys = loaded.listRegistryKeys().collect(Collectors.toSet());
    lookup = HolderLookup.Provider.create(Stream.concat(base.listRegistries().filter(r -> !keys.contains(r.key())), loaded.listRegistries()));
    for (var tags : pending) tags.apply();
    manager = new RecipeManager(lookup);
    manager.finalizeRecipeLoading(net.minecraft.world.flag.FeatureFlags.DEFAULT_FLAGS);
  }

  static String id(Item item) { return BuiltInRegistries.ITEM.getKey(item).toString(); }

  static class Server extends net.minecraft.server.dedicated.DedicatedServer {
    net.minecraft.server.ReloadableServerRegistries.Holder registries; net.minecraft.util.RandomSource random;
    private Server() { super(null, null, null, null, Optional.empty(), null, null, null, null, null); }
    public net.minecraft.server.ReloadableServerRegistries.Holder reloadableRegistries() { return registries; }
  }

  static class World extends net.minecraft.server.level.ServerLevel {
    Server server; BlockState state; List<ItemStack> drops; RegistryAccess access;
    private World() { super(null, null, null, null, null, null, false, 0L, List.of(), false); }
    public net.minecraft.server.MinecraftServer getServer() { return server; }
    public net.minecraft.util.RandomSource getRandom() { return server.random; }
    public net.minecraft.world.flag.FeatureFlagSet enabledFeatures() { return net.minecraft.world.flag.FeatureFlags.DEFAULT_FLAGS; }
    public RegistryAccess registryAccess() { return access; }
    public RecipeManager recipeAccess() { return manager; }
    public int getNextEntityId() { return 1; }
    public boolean addFreshEntity(net.minecraft.world.entity.Entity entity) { drops.add(((net.minecraft.world.entity.item.ItemEntity) entity).getItem().copy()); return true; }
    public BlockState getBlockState(BlockPos pos) { return state; }
    public void sendBlockUpdated(BlockPos pos, BlockState old, BlockState current, int flags) {}
    public void gameEvent(Holder<net.minecraft.world.level.gameevent.GameEvent> event, net.minecraft.world.phys.Vec3 at, net.minecraft.world.level.gameevent.GameEvent.Context context) {}
    public void blockEntityChanged(BlockPos pos) {}
    public void updateNeighbourForOutputSignal(BlockPos pos, net.minecraft.world.level.block.Block block) {}
  }

  static JsonObject facts() {
    var recipes = new JsonArray();
    for (var item : BuiltInRegistries.ITEM) {
      var input = new SingleRecipeInput(new ItemStack(item));
      long matches = manager.getRecipes().stream().filter(h -> h.value().getType() == RecipeType.CAMPFIRE_COOKING
          && ((CampfireCookingRecipe) h.value()).matches(input, null)).count();
      if (matches > 1) throw new AssertionError("Two campfire recipes match " + item);
      var found = manager.getRecipeFor(RecipeType.CAMPFIRE_COOKING, input, null);
      if (found.isEmpty()) continue;
      var recipe = found.get().value();
      var result = recipe.assemble(input);
      if (!result.getComponentsPatch().isEmpty()) throw new AssertionError("Unexpected campfire result patch " + found.get().id());
      var row = new JsonObject();
      row.addProperty("input", id(item));
      row.addProperty("result", id(result.getItem()));
      row.addProperty("count", result.getCount());
      row.addProperty("ticks", recipe.cookingTime());
      recipes.add(row);
    }
    var inputs = new JsonArray();
    var set = manager.propertySet(RecipePropertySet.CAMPFIRE_INPUT);
    for (var item : BuiltInRegistries.ITEM) if (set.test(new ItemStack(item))) inputs.add(id(item));
    var out = new JsonObject();
    out.addProperty("version", "26.3"); out.addProperty("data_version", 5023);
    out.addProperty("server_sha1", "33680f5f2ac32864d6d7cf5e56a705fdb3e05f4c");
    out.add("recipes", recipes);
    out.add("inputs", inputs);
    return out;
  }

  // `[op, ...]`: `["place", item, count, named]`, `["lit", n]`, `["unlit", n]`.
  static JsonArray op(Object... parts) {
    var out = new JsonArray();
    for (var p : parts) {
      if (p instanceof String s) out.add(s);
      else if (p instanceof Integer n) out.add(n);
      else if (p instanceof Boolean b) out.add(b);
    }
    return out;
  }

  static JsonArray place(String item) { return op("place", "minecraft:" + item, 1, false); }
  static JsonArray script(JsonArray... ops) { var out = new JsonArray(); for (var o : ops) out.add(o); return out; }

  static JsonArray scripts(JsonArray recipes) {
    var out = new JsonArray();
    // Every recipe: cooked to the tick, and its slot's progress left behind.
    for (var r : recipes) {
      var input = r.getAsJsonObject().get("input").getAsString().substring("minecraft:".length());
      int ticks = r.getAsJsonObject().get("ticks").getAsInt();
      out.add(script(place(input), op("lit", ticks - 1), op("lit", 1), op("lit", 1), op("unlit", 3), op("unlit", ticks)));
    }
    // Four at once, staggered; a fifth refused; put out mid-cook, lit again.
    out.add(script(place("beef"), op("lit", 100), place("porkchop"), op("lit", 50), place("potato"), place("kelp"),
        place("cod"), op("lit", 200), op("unlit", 40), op("unlit", 1), op("lit", 10), op("unlit", 500), op("lit", 600), op("lit", 1)));
    // Items that are not campfire inputs; a stack places one; a named input
    // cooks into a plain result; refilling a cooked slot.
    out.add(script(place("stone"), place("cooked_beef"), op("place", "minecraft:mutton", 5, false), op("lit", 599), op("lit", 1),
        op("place", "minecraft:salmon", 1, true), op("lit", 600), place("rabbit"), op("unlit", 7), op("lit", 1)));
    // Unlit from the start: nothing cooks, nothing counts.
    out.add(script(place("chicken"), op("unlit", 20), op("lit", 1), op("unlit", 1)));
    return out;
  }

  static JsonElement spec(ItemStack stack) {
    if (stack.isEmpty()) return JsonNull.INSTANCE;
    var row = new JsonArray(); row.add(id(stack.getItem())); row.add(stack.getCount());
    row.add(stack.has(DataComponents.CUSTOM_NAME));
    var copy = new ItemStack(stack.getItem(), stack.getCount());
    if (stack.has(DataComponents.CUSTOM_NAME)) copy.set(DataComponents.CUSTOM_NAME, Component.literal("Named"));
    if (!ItemStack.matches(stack, copy)) throw new AssertionError("Unexpected campfire stack " + stack);
    return row;
  }

  static JsonArray ints(CampfireBlockEntity campfire, String name) throws Exception {
    var f = CampfireBlockEntity.class.getDeclaredField(name); f.setAccessible(true);
    var out = new JsonArray(); for (int v : (int[]) f.get(campfire)) out.add(v); return out;
  }

  static String hex(net.minecraft.nbt.Tag tag) throws Exception {
    var bytes = new ByteArrayOutputStream();
    NbtIo.writeAnyTag(tag, new DataOutputStream(bytes));
    return HexFormat.of().formatHex(bytes.toByteArray());
  }

  static JsonArray ticks(JsonArray scripts) throws Exception {
    var u = sun.misc.Unsafe.class.getDeclaredField("theUnsafe"); u.setAccessible(true); var unsafe = (sun.misc.Unsafe) u.get(null);
    var server = (Server) unsafe.allocateInstance(Server.class);
    server.registries = new net.minecraft.server.ReloadableServerRegistries.Holder(lookup); server.random = net.minecraft.util.RandomSource.create(23);
    var cases = new JsonArray();
    for (var script : scripts) {
      var world = (World) unsafe.allocateInstance(World.class);
      world.server = server; world.drops = new ArrayList<>(); world.access = RegistryAccess.fromRegistryOfRegistries(BuiltInRegistries.REGISTRY);
      world.state = Blocks.CAMPFIRE.defaultBlockState();
      var campfire = new CampfireBlockEntity(BlockPos.ZERO, world.state); campfire.setLevel(world);
      var check = RecipeManager.createCheck(RecipeType.CAMPFIRE_COOKING);
      var states = new JsonArray();
      for (var element : script.getAsJsonArray()) {
        var o = element.getAsJsonArray(); var kind = o.get(0).getAsString();
        var row = new JsonObject();
        switch (kind) {
          case "place" -> {
            var item = BuiltInRegistries.ITEM.getValue(Identifier.parse(o.get(1).getAsString()));
            var held = new ItemStack(item, o.get(2).getAsInt());
            if (o.get(3).getAsBoolean()) held.set(DataComponents.CUSTOM_NAME, Component.literal("Named"));
            // `CampfireBlock.useItemOn` tries only `CAMPFIRE_INPUT` items.
            boolean input = manager.propertySet(RecipePropertySet.CAMPFIRE_INPUT).test(held);
            row.addProperty("input", input);
            row.addProperty("placed", input && campfire.placeFood(world, null, held));
            row.addProperty("held", held.getCount());
          }
          case "lit" -> {
            world.state = world.state.setValue(CampfireBlock.LIT, true);
            for (int i = 0; i < o.get(1).getAsInt(); i++) CampfireBlockEntity.cookTick(world, BlockPos.ZERO, world.state, campfire, check);
          }
          case "unlit" -> {
            world.state = world.state.setValue(CampfireBlock.LIT, false);
            for (int i = 0; i < o.get(1).getAsInt(); i++) CampfireBlockEntity.cooldownTick(world, BlockPos.ZERO, world.state, campfire);
          }
          default -> throw new IllegalArgumentException(kind);
        }
        var slots = new JsonArray(); for (var stack : campfire.getItems()) slots.add(spec(stack)); row.add("slots", slots);
        row.add("progress", ints(campfire, "cookingProgress"));
        row.add("totals", ints(campfire, "cookingTime"));
        var drops = new JsonArray(); for (var d : world.drops) drops.add(spec(d)); row.add("drops", drops);
        world.drops.clear();
        row.addProperty("update", hex(campfire.getUpdateTag(lookup)));
        states.add(row);
      }
      var row = new JsonObject(); row.add("ops", script); row.add("states", states); cases.add(row);
    }
    return cases;
  }

  public static void main(String[] args) throws Exception {
    load();
    switch (args[0]) {
      case "facts" -> {
        var facts = facts();
        Files.writeString(Path.of(args[1]), new GsonBuilder().setPrettyPrinting().create().toJson(facts) + "\n");
        System.out.println("PASS: " + facts.getAsJsonArray("recipes").size() + " campfire recipes, "
            + facts.getAsJsonArray("inputs").size() + " campfire inputs.");
      }
      case "tick" -> {
        var cases = ticks(scripts(facts().getAsJsonArray("recipes")));
        Files.writeString(Path.of(args[1]), new GsonBuilder().serializeNulls().create().toJson(cases));
        System.out.println("PASS: " + cases.size() + " vanilla campfire scripts through placeFood, cookTick and cooldownTick.");
      }
      default -> throw new IllegalArgumentException("usage: CampfireOracle facts|tick OUT.json");
    }
  }
}
