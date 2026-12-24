import com.google.gson.*;
import com.mojang.serialization.JsonOps;
import java.nio.file.*;
import java.util.*;
import java.util.function.*;
import java.util.stream.*;
import net.minecraft.core.*;
import net.minecraft.core.component.DataComponents;
import net.minecraft.core.registries.*;
import net.minecraft.network.chat.Component;
import net.minecraft.network.protocol.game.*;
import net.minecraft.resources.*;
import net.minecraft.server.packs.*;
import net.minecraft.server.packs.repository.*;
import net.minecraft.world.flag.FeatureFlags;
import net.minecraft.world.item.*;
import net.minecraft.world.item.alchemy.*;
import net.minecraft.world.item.crafting.*;
import net.minecraft.world.item.enchantment.Enchantment;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.entity.*;

/**
 * Recipes of data packs (VMC-008a). Each scenario is two packs, one over the
 * other, with random recipes of every kind under names of their own and of
 * vanilla's, item tags and filters, loaded by vanilla's own resource manager:
 * the recipes there are then, what a client is sent of them, and what random
 * grids, furnaces, campfires, smithing tables, stonecutters and stands make.
 * A recipe vanilla's codec refuses is in the packs too and named as such; it is
 * kept from vanilla, which would refuse the packs for it.
 *
 *     PackRecipesOracle OUT
 */
public class PackRecipesOracle extends CraftingOracle {
  static final int SCENARIOS = 24, RECIPES = 150;
  static final Gson gson = new Gson();
  static final Set<String> NO_INGREDIENTS = Set.of("type", "result", "output", "category", "group", "pattern", "show_notification", "experience", "cookingtime", "material_count", "add_material_count_to_result", "allowed_generations", "input", "reagent", "shapes", "ingredients", "key");
  static Map<String, List<JsonObject>> byType;
  static List<String> tags;

  static JsonElement json(String text) { return JsonParser.parseString(text); }
  static String name(Holder<Item> item) { return item.unwrapKey().orElseThrow().identifier().toString(); }
  static JsonPrimitive item() { return new JsonPrimitive(name(pick(every))); }

  /** Few items, so that recipes meet. */
  static JsonElement plain() {
    return one(4) ? item() : new JsonPrimitive("minecraft:" + pick(new String[] {"stick", "stone", "oak_planks", "iron_ingot", "diamond", "raw_iron", "beef", "potion", "splash_potion", "gunpowder", "leather_boots", "iron_sword", "white_wool", "red_dye", "paper", "firework_star"}));
  }

  static JsonElement ingredient() {
    if (one(60)) return json(pick(new String[] {"[]", "\"minecraft:air\"", "\"minecraft:nothing\"", "\"#t:nowhere\"", "{}", "3", "[\"#minecraft:planks\"]", "\"Stick\"", "[\"stick\",\"stick\"]", "{\"id\":\"stick\"}"}));
    if (one(4)) return new JsonPrimitive("#" + pick(tags));
    if (one(4)) { var list = new JsonArray(); for (int n = 1 + random.nextInt(3); n >= 0; n--) list.add(plain()); return list; }
    return plain();
  }

  static JsonElement result() {
    if (one(12)) return plain();
    if (one(50)) return json(pick(new String[] {"{}", "{\"id\":\"air\"}", "{\"id\":\"stick\",\"count\":0}", "{\"id\":\"stick\",\"count\":100}", "{\"id\":\"stick\",\"count\":2.5}", "{\"id\":\"stick\",\"count\":\"2\"}", "{\"id\":\"iron_sword\",\"count\":2}", "{\"id\":\"stick\",\"components\":{\"nothing\":1}}", "{\"id\":\"stick\",\"components\":[]}", "{\"item\":\"stick\"}"}));
    var out = new JsonObject();
    var item = pick(every);
    out.addProperty("id", name(item));
    if (one(2)) out.addProperty("count", 1 + random.nextInt(new ItemStack(item).getMaxStackSize()));
    if (one(4)) out.add("components", json(pick(new String[] {"{\"custom_name\":\"Made\"}", "{\"minecraft:custom_name\":{\"text\":\"Made\",\"color\":\"red\"},\"enchantment_glint_override\":true}", "{\"lore\":[\"a\",\"b\"],\"rarity\":\"epic\"}", "{\"!minecraft:max_stack_size\":{},\"dyed_color\":255}", "{\"enchantments\":{\"sharpness\":3}}"})));
    return out;
  }

  static JsonElement number(boolean whole) {
    if (one(20)) return json(pick(new String[] {"-5", "0", "\"7\"", "1e40", "true", "2.5", "3000000000", "null"}));
    return whole ? new JsonPrimitive(random.nextInt(400)) : new JsonPrimitive(random.nextInt(4000) / 100.0);
  }

  static JsonElement bounds(int most) {
    if (one(8)) return json(pick(new String[] {"0", "9", "{}", "{\"min\":3,\"max\":2}", "{\"min\":2}", "{\"max\":2}", "\"1\"", "{\"min\":1,\"max\":99}"}));
    int least = random.nextInt(most) + 1;
    if (one(3)) return new JsonPrimitive(least);
    return json("{\"min\":" + least + ",\"max\":" + (least + random.nextInt(most - least + 1)) + "}");
  }

  static JsonElement potion(JsonElement old) {
    if (!old.isJsonObject()) return ingredient();
    var out = old.deepCopy().getAsJsonObject();
    if (one(2)) out.add("item", ingredient());
    if (one(4)) out.add("potion_contents", json(pick(new String[] {"{\"potions\":\"minecraft:swiftness\"}", "{\"potions\":[\"water\",\"awkward\"]}", "{}", "{\"potions\":[]}", "{\"potions\":\"nothing\"}", "{\"potions\":\"\"}", "3", "{\"potions\":\"#t:nowhere\"}"})));
    if (one(8)) out.remove("potion_contents");
    return out;
  }

  static void shaped(JsonObject form) {
    int width = 1 + random.nextInt(3), height = 1 + random.nextInt(3);
    var rows = new JsonArray();
    var used = new TreeSet<Character>();
    for (int y = 0; y < height; y++) {
      var row = new StringBuilder();
      for (int x = 0; x < width; x++) { char c = pick(new Character[] {'a', 'a', 'b', 'c', ' '}); row.append(c); if (c != ' ') used.add(c); }
      if (one(200)) row.append(' ');
      rows.add(row.toString());
    }
    if (one(100)) used.add('d');
    if (one(100) && !used.isEmpty()) used.remove(used.first());
    var key = new JsonObject();
    for (char c : used) key.add(String.valueOf(c), ingredient());
    form.add("pattern", rows);
    form.add("key", key);
  }

  /** One of vanilla's recipes with much of it changed. */
  static JsonObject recipe() {
    var form = pick(byType.get(pick(new ArrayList<>(byType.keySet())))).deepCopy();
    var type = form.get("type").getAsString();
    if (type.equals("minecraft:crafting_shaped") && !one(4)) shaped(form);
    for (var key : new ArrayList<>(form.keySet())) {
      if (key.equals("ingredients") && !one(3)) {
        var list = new JsonArray();
        for (int n = one(60) ? 9 : random.nextInt(one(3) ? 8 : 3); n >= 0; n--) list.add(ingredient());
        form.add(key, list);
      } else if (key.equals("shapes") && one(2)) {
        var shapes = new JsonObject();
        for (var shape : List.of("small_ball", "large_ball", "star", "creeper", "burst")) if (one(2)) shapes.add(shape, ingredient());
        if (one(20)) shapes.add("square", ingredient());
        form.add(key, shapes);
      } else if ((type.equals("minecraft:brewing") && key.equals("input")) || key.equals("reagent")) form.add(key, potion(form.get(key)));
      else if ((key.equals("input") || (key.equals("pattern") && type.equals("minecraft:smithing_trim")) || !NO_INGREDIENTS.contains(key)) && one(2))
        form.add(key, key.equals("pattern") ? json(pick(new String[] {"\"minecraft:wild\"", "\"rib\"", "\"nothing\""})) : ingredient());
      else if ((key.equals("result") || key.equals("output")) && !one(4)) form.add(key, result());
      if (one(300)) form.remove(key);
    }
    if (form.has("cookingtime")) { if (one(2)) form.add("experience", number(false)); if (one(2)) form.add("cookingtime", number(true)); if (one(20)) form.remove("cookingtime"); }
    if (type.endsWith("transmute")) { if (one(2)) form.add("material_count", bounds(8)); if (one(3)) form.addProperty("add_material_count_to_result", one(2)); if (one(3)) form.add("result", json("{\"components\":{\"custom_name\":\"Changed\"}}")); }
    if (type.endsWith("bookcloning") && one(2)) form.add("allowed_generations", bounds(2));
    if (type.startsWith("minecraft:smithing_transform") && one(6)) form.remove(one(2) ? "template" : "addition");
    if (one(6)) form.addProperty("show_notification", one(2));
    if (one(4)) form.addProperty("group", pick(new String[] {"", "sticks", "planks", "gruppe ü"}));
    if (one(6)) form.addProperty("category", pick(new String[] {"building", "redstone", "equipment", "misc", "food", "blocks", "none"}));
    if (one(100)) form.addProperty("type", pick(new String[] {"minecraft:nothing", "crafting_shapeless", "t:smelting", "smelting"}));
    return form;
  }

  static List<ItemStack> grid(JsonObject form, DynamicIngredients read, Recipe<?> recipe) throws Exception {
    var type = form.get("type").getAsString();
    if (recipe instanceof ShapedRecipe || recipe instanceof ShapelessRecipe || recipe instanceof TransmuteRecipe || recipe instanceof DyeRecipe || recipe instanceof ImbueRecipe || recipe instanceof RepairItemRecipe) {
      if (!(recipe instanceof RepairItemRecipe) && !(recipe instanceof ShapedRecipe) && recipe.placementInfo().ingredients().isEmpty()) return null;
      if (recipe instanceof ShapedRecipe shaped) for (var i : shaped.getIngredients()) if (i.isPresent() && i.get().isEmpty()) return null;
      return grid((CraftingRecipe) recipe, 3);
    }
    Function<String, ItemStack> of = key -> { var i = read.of(form.get(key)); return i.isEmpty() ? ItemStack.EMPTY : dressed(taken(i)); };
    var cells = new ArrayList<>(Collections.nCopies(9, ItemStack.EMPTY));
    if (type.endsWith("decorated_pot")) { int cell = 1; for (var side : List.of("back", "left", "right", "front")) { cells.set(cell, of.apply(side)); cell += 2; } }
    else if (type.endsWith("mapextending")) for (int i = 0; i < 9; i++) cells.set(i, of.apply(i == 4 ? "map" : "material"));
    else {
      int cell = 0;
      for (var key : form.keySet()) {
        if (Set.of("type", "result", "allowed_generations", "show_notification", "group", "category").contains(key)) continue;
        if (key.equals("shapes")) {
          var shapes = form.getAsJsonObject(key);
          if (one(2) && shapes.size() > 0 && cell < 9) { var i = read.of(pick(new ArrayList<>(shapes.asMap().values()))); if (!i.isEmpty()) cells.set(cell++, dressed(taken(i))); }
        } else if (Set.of("trail", "twinkle", "star").contains(key) && one(2)) continue;
        else for (int n = Set.of("source", "map", "target", "trail", "twinkle", "shell").contains(key) || key.equals("banner") ? 0 : random.nextInt(3); n >= 0 && cell < 9; n--) cells.set(cell++, of.apply(key));
      }
      if (type.endsWith("bannerduplicate") && cell == 1) cells.set(cell, new ItemStack(cells.get(0).getItem()));
      Collections.shuffle(cells, random);
    }
    return cells;
  }

  interface DynamicIngredients { Ingredient of(JsonElement form); }

  static <I extends RecipeInput, T extends Recipe<I>> JsonArray made(RecipeManager manager, RecipeType<T> type, I input, net.minecraft.world.level.Level world, Function<T, List<Object>> more) {
    var row = new JsonArray();
    manager.getRecipeFor(type, input, world).ifPresent(found -> {
      row.add(found.id().identifier().toString());
      row.add(hex(found.value().assemble(input)));
      for (var value : more.apply(found.value())) row.add((Number) value);
    });
    return row;
  }

  static CookingTickOracle.Server server;

  /** A furnace of a kind that cooks `stack`, close to done: what each of some ticks makes of it. */
  static void burn(sun.misc.Unsafe unsafe, RecipeManager manager, AbstractCookingRecipe recipe, ItemStack stack, JsonArray rows) throws Exception {
    var block = recipe instanceof SmeltingRecipe ? Blocks.FURNACE : recipe instanceof SmokingRecipe ? Blocks.SMOKER : recipe instanceof BlastingRecipe ? Blocks.BLAST_FURNACE : null;
    if (block == null) return;
    var world = (CookingTickOracle.World) unsafe.allocateInstance(CookingTickOracle.World.class);
    world.server = server; world.manager = manager; world.drops = new ArrayList<>(); world.state = block.defaultBlockState();
    AbstractFurnaceBlockEntity furnace = block == Blocks.FURNACE ? new FurnaceBlockEntity(BlockPos.ZERO, world.state) : block == Blocks.SMOKER ? new SmokerBlockEntity(BlockPos.ZERO, world.state) : new BlastFurnaceBlockEntity(BlockPos.ZERO, world.state);
    furnace.setLevel(world);
    if (!one(4)) furnace.setItem(1, new ItemStack(Items.COAL, 2));
    if (one(3)) { var made = recipe.assemble(new SingleRecipeInput(stack)); if (!made.isEmpty()) furnace.setItem(2, made.copyWithCount(1 + random.nextInt(made.getMaxStackSize()))); }
    furnace.setItem(0, stack.copyWithCount(Math.min(3, stack.getMaxStackSize())));
    int total = CookingTickOracle.field("cookingTotalTime").getInt(furnace);
    CookingTickOracle.field("cookingTimer").setInt(furnace, Math.max(0, total - random.nextInt(4)));
    if (one(3)) { CookingTickOracle.field("litTimeRemaining").setInt(furnace, 1 + random.nextInt(9)); CookingTickOracle.field("litTotalTime").setInt(furnace, 1600); world.state = world.state.setValue(AbstractFurnaceBlock.LIT, true); }
    for (int tick = 0; tick < 6; tick++) {
      if (tick == 4) furnace.setItem(0, ItemStack.EMPTY);
      var row = new JsonArray();
      row.add(CookingTickOracle.observe(furnace, world));
      AbstractFurnaceBlockEntity.serverTick(world, BlockPos.ZERO, world.state, furnace);
      furnace.setBlockState(world.state);
      row.add(CookingTickOracle.observe(furnace, world));
      rows.add(row);
    }
  }

  static Path write(Path dir, String pack, Map<String, String> files) throws Exception {
    for (var file : files.entrySet()) {
      var path = dir.resolve(pack).resolve(file.getKey());
      Files.createDirectories(path.getParent());
      Files.writeString(path, file.getValue());
    }
    return dir.resolve(pack);
  }

  static PackResources open(String pack, Path path) {
    return new PathPackResources(new PackLocationInfo(pack, Component.literal(pack), PackSource.WORLD, Optional.empty()), path);
  }

  static String tag(boolean replace, String... values) {
    var form = new JsonObject();
    var list = new JsonArray();
    for (var value : values) list.add(value.startsWith("?") ? json("{\"id\":\"" + value.substring(1) + "\",\"required\":false}") : new JsonPrimitive(value));
    form.add("values", list);
    if (replace) form.addProperty("replace", true);
    return gson.toJson(form);
  }

  static void tags(Map<String, String> first, Map<String, String> second) {
    var ingots = Stream.generate(() -> plain().getAsString()).limit(3).toArray(String[]::new);
    first.put("data/t/tags/item/own.json", tag(false, ingots));
    first.put("data/t/tags/item/nested/both.json", tag(false, "#t:own", "?minecraft:nothing", "?#t:nowhere", "minecraft:bone"));
    first.put("data/t/tags/item/empty.json", tag(false));
    first.put("data/t/tags/item/broken.json", tag(false, "minecraft:nothing"));
    first.put("data/t/tags/item/hidden.json", tag(false, "minecraft:bone"));
    first.put("data/minecraft/tags/item/planks.json", tag(false, "minecraft:bone", "#t:own"));
    second.put("data/t/tags/item/own.json", tag(one(2), plain().getAsString()));
    second.put("data/minecraft/tags/item/stone_tool_materials.json", tag(true, plain().getAsString(), "minecraft:flint"));
    if (one(2)) second.put("data/minecraft/tags/item/coals.json", tag(true));
  }

  static JsonObject scenario(int number, Path dir, sun.misc.Unsafe unsafe) throws Exception {
    boolean tagged = number % 2 == 1;
    var packs = List.of(new TreeMap<String, String>(), new TreeMap<String, String>());
    packs.get(0).put("pack.mcmeta", "{\"pack\":{\"description\":\"\",\"min_format\":121,\"max_format\":121}}");
    var filter = number % 3 == 0 ? "" : ",\"filter\":{\"block\":[{\"namespace\":\"minecraft\",\"path\":\"recipe/.*(stairs|_slab|iron_ingot).*\"},{\"namespace\":\"t\",\"path\":\"/(hidden|r1)\"}]}";
    packs.get(1).put("pack.mcmeta", "{\"pack\":{\"description\":\"\",\"min_format\":121,\"max_format\":121}" + filter + "}");
    if (tagged) tags(packs.get(0), packs.get(1));
    tags = new ArrayList<>(List.of("minecraft:planks", "minecraft:stone_tool_materials", "minecraft:coals", "minecraft:dyes", "minecraft:logs"));
    if (tagged) tags.addAll(List.of("t:own", "t:nested/both", "t:empty", "t:broken", "t:hidden"));
    var home = dir.resolve("" + number);
    var resources = new ArrayList<PackResources>();
    resources.add(ServerPacksSource.createVanillaPackSource().fullResources());
    for (int i = 0; i < 2; i++) resources.add(open("" + i, write(home, "" + i, packs.get(i))));

    // With the packs' tags, which recipes are good is known.
    var lookup = RecipeBookOracle.load(resources, List.of());
    var ops = lookup.createSerializationContext(JsonOps.INSTANCE);
    var vanilla = new ArrayList<>(CraftingOracle.lookup.lookupOrThrow(Registries.RECIPE).listElementIds().map(id -> id.identifier().toString()).toList());
    var refused = new TreeSet<String>();
    var good = new LinkedHashMap<String, JsonObject>();
    for (int n = 0; n < RECIPES; n++) {
      var form = recipe();
      boolean taken = good(ops, form), ours = !taken || !one(3);
      var name = ours ? "t:r" + (n < 100 ? "" : "/") + n : pick(vanilla);
      var file = "data/" + name.replace(":", "/recipe/") + ".json";
      var pack = random.nextInt(2);
      if (taken) {
        write(home, "" + pack, Map.of(file, gson.toJson(form)));
        good.put(name, form);
        if (ours && one(8)) packs.get(1 - pack).put(file, gson.toJson(recipe(ops)));
      } else {
        // The filter must not hide it.
        name = "t:bad" + n;
        file = "data/t/recipe/bad" + n + ".json";
        refused.add(name);
      }
      packs.get(pack).put(file, gson.toJson(form));
    }
    for (int i = 0; i < 2; i++) for (var file : packs.get(i).entrySet()) if (!file.getKey().contains("/bad")) write(home, "" + i, Map.of(file.getKey(), file.getValue()));
    lookup = RecipeBookOracle.load(resources, net.minecraft.resources.RegistryDataLoader.RELOADABLE_REGISTRIES.stream().filter(r -> r.key() == (Object) Registries.RECIPE).collect(Collectors.toList()));
    var manager = new RecipeManager(lookup);
    manager.finalizeRecipeLoading(FeatureFlags.VANILLA_SET);
    var world = world(unsafe, manager);

    var out = new JsonObject();
    var files = new JsonArray();
    for (var pack : packs) files.add(gson.toJsonTree(pack));
    out.add("packs", files);
    out.add("refused", gson.toJsonTree(refused));
    var names = new JsonArray();
    for (var holder : manager.getRecipes()) names.add(holder.id().identifier().toString());
    out.add("names", names);
    if (!tagged) {
      out.addProperty("update", StonecutterOracle.packet(manager));
      var all = RecipeBookOracle.rows(manager).stream().flatMap(r -> r.entries(true).stream()).toList();
      out.addProperty("book", RecipeBookOracle.hex(ClientboundRecipeBookAddPacket.STREAM_CODEC, new ClientboundRecipeBookAddPacket(all, false)));
    }
    var after = lookup.createSerializationContext(JsonOps.INSTANCE);
    DynamicIngredients read = form -> Ingredient.CODEC.parse(after, form).getOrThrow();
    var cases = new JsonObject();
    for (var kind : List.of("craft", "cook", "burn", "smith", "cut", "brew")) cases.add(kind, new JsonArray());
    for (var holder : manager.getRecipes()) {
      var name = holder.id().identifier().toString();
      var recipe = holder.value();
      boolean pack = good.containsKey(name);
      if (!pack && !one(60)) continue;
      var form = Recipe.DIRECT_CODEC.encodeStart(after, recipe).getOrThrow().getAsJsonObject();
      Function<Optional<Ingredient>, ItemStack> some = i -> i.isEmpty() || i.get().isEmpty() || one(12) ? (one(2) ? ItemStack.EMPTY : new ItemStack(pick(every))) : dressed(taken(i.get()));
      for (int n = pack ? 4 : 1; n > 0; n--) {
        var row = new JsonArray();
        if (recipe instanceof CraftingRecipe) {
          var grid = grid(form, read, recipe);
          if (grid == null) continue;
          row.add(hexes(grid));
          row.add(made(manager, RecipeType.CRAFTING, CraftingInput.of(3, 3, grid), world, r -> List.of()));
          cases.getAsJsonArray("craft").add(row);
        } else if (recipe instanceof AbstractCookingRecipe cooking) {
          var stack = some.apply(Optional.of(cooking.input()));
          if (stack.isEmpty()) continue;
          var input = new SingleRecipeInput(stack);
          row.add(hex(stack));
          row.add(made(manager, RecipeType.SMELTING, input, world, r -> List.of(r.cookingTime(), Float.floatToIntBits(r.experience()))));
          row.add(made(manager, RecipeType.BLASTING, input, world, r -> List.of(r.cookingTime(), Float.floatToIntBits(r.experience()))));
          row.add(made(manager, RecipeType.SMOKING, input, world, r -> List.of(r.cookingTime(), Float.floatToIntBits(r.experience()))));
          row.add(made(manager, RecipeType.CAMPFIRE_COOKING, input, world, r -> List.of(r.cookingTime(), Float.floatToIntBits(r.experience()))));
          cases.getAsJsonArray("cook").add(row);
          if (n == 1 || one(3)) burn(unsafe, manager, cooking, stack, cases.getAsJsonArray("burn"));
        } else if (recipe instanceof SmithingRecipe smithing) {
          var input = new SmithingRecipeInput(some.apply(smithing.templateIngredient()), some.apply(Optional.of(smithing.baseIngredient())), some.apply(smithing.additionIngredient()));
          row.add(hexes(List.of(input.template(), input.base(), input.addition())));
          row.add(made(manager, RecipeType.SMITHING, input, world, r -> List.of()));
          cases.getAsJsonArray("smith").add(row);
        } else if (recipe instanceof StonecutterRecipe cutting) {
          var stack = some.apply(Optional.of(cutting.input()));
          if (stack.isEmpty()) continue;
          row.add(hex(stack));
          var shown = new JsonArray();
          for (var entry : manager.stonecutterRecipes().selectByInput(stack).entries()) {
            var cut = entry.recipe().recipe().orElseThrow();
            shown.add(cut.id().identifier().toString());
            shown.add(hex(cut.value().assemble(new SingleRecipeInput(stack))));
          }
          row.add(shown);
          cases.getAsJsonArray("cut").add(row);
        } else if (recipe instanceof BrewingRecipe brewing) {
          var bottle = some.apply(Optional.of(brewing.getInput().ingredient()));
          var asked = brewing.getInput().potions().flatMap(p -> p.potions()).map(p -> p.stream().toList()).orElse(List.of());
          if (!asked.isEmpty() && !one(6) && !bottle.isEmpty()) bottle.set(DataComponents.POTION_CONTENTS, new PotionContents(pick(asked)));
          var reagent = some.apply(Optional.of(brewing.getReagent().ingredient()));
          if (bottle.isEmpty() || reagent.isEmpty()) continue;
          row.add(hexes(List.of(bottle, reagent)));
          row.add(made(manager, RecipeType.BREWING, new BrewingInput(bottle, reagent), world, r -> List.of()));
          cases.getAsJsonArray("brew").add(row);
        }
      }
    }
    out.add("cases", cases);
    return out;
  }

  static boolean good(RegistryOps<JsonElement> ops, JsonObject form) {
    // A pattern of nothing but spaces is past its codec's own care.
    try { return Recipe.DIRECT_CODEC.parse(ops, form).isSuccess(); } catch (ArrayIndexOutOfBoundsException e) { return false; }
  }

  /** Another good recipe. */
  static JsonObject recipe(RegistryOps<JsonElement> ops) {
    while (true) { var form = recipe(); if (good(ops, form)) return form; }
  }

  public static void main(String[] args) throws Exception {
    lookup = RecipeBookOracle.load();
    var ops = lookup.createSerializationContext(JsonOps.INSTANCE);
    every = BuiltInRegistries.ITEM.listElements().filter(i -> i.value() != Items.AIR).map(i -> (Holder<Item>) i).toList();
    enchantments = RecipeBookOracle.registries.lookupOrThrow(Registries.ENCHANTMENT).listElements().map(e -> (Holder<Enchantment>) e).toList();
    patterns = RecipeBookOracle.registries.lookupOrThrow(Registries.BANNER_PATTERN).listElements().map(e -> (Holder<BannerPattern>) e).toList();
    potions = BuiltInRegistries.POTION.listElements().map(p -> (Holder<Potion>) p).toList();
    byType = new TreeMap<>();
    for (var holder : new RecipeManager(lookup).getRecipes()) {
      var form = Recipe.DIRECT_CODEC.encodeStart(ops, holder.value()).getOrThrow().getAsJsonObject();
      byType.computeIfAbsent(form.get("type").getAsString(), t -> new ArrayList<>()).add(form);
    }
    // There is one of these for good: a second is one too many for vanilla's registry.
    byType.remove("minecraft:crafting_special_repairitem");
    var field = sun.misc.Unsafe.class.getDeclaredField("theUnsafe"); field.setAccessible(true);
    var unsafe = (sun.misc.Unsafe) field.get(null);
    CookingTickOracle.access = RecipeBookOracle.registries;
    server = (CookingTickOracle.Server) unsafe.allocateInstance(CookingTickOracle.Server.class);
    server.registries = new net.minecraft.server.ReloadableServerRegistries.Holder(lookup);
    server.random = net.minecraft.util.RandomSource.create(17);
    var dir = Files.createTempDirectory("pack-recipes");
    var out = new JsonArray();
    var counts = new TreeMap<String, Integer>();
    for (int i = 0; i < SCENARIOS; i++) {
      var scenario = scenario(i, dir, unsafe);
      out.add(scenario);
      counts.merge("refused", scenario.getAsJsonArray("refused").size(), Integer::sum);
      for (var kind : scenario.getAsJsonObject("cases").entrySet())
        for (var row : kind.getValue().getAsJsonArray()) {
          counts.merge(kind.getKey(), 1, Integer::sum);
          if (kind.getKey().equals("burn")) continue;
          var made = row.getAsJsonArray().get(row.getAsJsonArray().size() - 1).getAsJsonArray();
          if (!made.isEmpty()) counts.merge(kind.getKey() + " made", 1, Integer::sum);
        }
    }
    try (var files = Files.walk(dir)) { for (var path : files.sorted(Comparator.reverseOrder()).toList()) Files.delete(path); }
    Files.writeString(Path.of(args[0]), gson.toJson(out));
    System.out.println("PASS: " + SCENARIOS + " worlds of two packs: " + counts);
  }
}
