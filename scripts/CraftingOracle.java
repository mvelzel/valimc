import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import java.util.stream.*;
import net.minecraft.core.*;
import net.minecraft.core.component.DataComponents;
import net.minecraft.core.registries.*;
import net.minecraft.network.chat.Component;
import net.minecraft.resources.*;
import net.minecraft.server.network.Filterable;
import net.minecraft.world.flag.FeatureFlags;
import net.minecraft.world.inventory.*;
import net.minecraft.world.item.*;
import net.minecraft.world.item.alchemy.*;
import net.minecraft.world.item.component.*;
import net.minecraft.world.item.crafting.*;
import net.minecraft.world.item.enchantment.*;
import net.minecraft.world.level.Level;
import net.minecraft.world.level.block.entity.*;
import net.minecraft.world.level.saveddata.maps.*;
import it.unimi.dsi.fastutil.ints.IntList;

/**
 * Crafting by vanilla's own recipes and menus (VMC-033j): random grids for
 * every crafting recipe there is, with items that carry components of their
 * own, whole and spoilt, and what each makes and leaves behind; then clicks
 * on the result in the inventory and at a table.
 *
 *     CraftingOracle GRIDS CLICKS
 */
public class CraftingOracle extends PlayerCraftingOracle {
  /** The menus' world, with maps 0 to 9 of scales 0 to 4. */
  static class Maps extends MenuWorld {
    Map<Integer, MapItemSavedData> maps; int next;
    @Override public MapItemSavedData getMapData(MapId id) {
      return id.id() < 10 ? MapItemSavedData.createForClient((byte) (id.id() % 5), false, Level.OVERWORLD) : maps.get(id.id());
    }
    @Override public void setMapData(MapId id, MapItemSavedData data) { maps.put(id.id(), data); }
    @Override public MapId getFreeMapId() { return new MapId(next++); }
    @Override public net.minecraft.util.RandomSource getRandom() { return net.minecraft.util.RandomSource.create(1); }
  }

  /** A player whose bundles rustle for nobody. */
  static class Quiet extends MenuPlayer {
    @Override public void playSound(net.minecraft.sounds.SoundEvent sound, float volume, float pitch) {}
  }

  static final Random random = new Random(3310);
  static HolderLookup.Provider lookup;
  static List<Holder<Item>> every;
  static List<Holder<Enchantment>> enchantments;
  static List<Holder<BannerPattern>> patterns;
  static List<Holder<Potion>> potions;

  static boolean one(int in) { return random.nextInt(in) == 0; }
  static <T> T pick(List<T> of) { return of.get(random.nextInt(of.size())); }
  static <T> T pick(T[] of) { return of[random.nextInt(of.length)]; }
  static IntList colours(int most) { return IntList.of(random.ints(random.nextInt(most + 1), 0, 1 << 24).toArray()); }
  static ItemStack of(String name) { return stack(name, 1); }
  static ItemStack dye() { return of(pick(DyeColor.values()).getSerializedName() + "_dye"); }
  static ItemStack ofTag(String tag) {
    return new ItemStack(pick(BuiltInRegistries.ITEM.getOrThrow(net.minecraft.tags.TagKey.create(Registries.ITEM, Identifier.parse("minecraft:" + tag))).stream().toList()));
  }

  static FireworkExplosion explosion() {
    return new FireworkExplosion(pick(FireworkExplosion.Shape.values()), colours(3), colours(2), one(2), one(2));
  }

  /** What makes items of one kind differ: now and then components that recipes read, or carry along. */
  static ItemStack dressed(ItemStack stack) {
    if (stack.isEmpty()) return stack;
    if (one(8)) stack.set(DataComponents.CUSTOM_NAME, Component.literal(pick(new String[] {"Named", "Other"})));
    if (one(20)) stack.set(DataComponents.ENCHANTMENT_GLINT_OVERRIDE, one(2));
    if (one(40)) stack.set(DataComponents.DYE, pick(DyeColor.values()));
    if (one(60)) stack.remove(DataComponents.DYE);
    if (stack.isDamageableItem()) {
      if (!one(4)) stack.setDamageValue(random.nextInt(stack.getMaxDamage()));
      if (one(10)) stack.set(DataComponents.MAX_DAMAGE, 1 + random.nextInt(3000));
      if (one(30)) stack.remove(DataComponents.DAMAGE);
      if (!one(3)) for (int n = random.nextInt(3); n >= 0; n--) stack.enchant(pick(enchantments), 1 + random.nextInt(3));
    }
    if (stack.is(Items.FIREWORK_STAR) && !one(8)) stack.set(DataComponents.FIREWORK_EXPLOSION, explosion());
    if ((stack.getItem() instanceof BannerItem || stack.is(Items.SHIELD)) && one(2)) {
      var layers = new ArrayList<BannerPatternLayers.Layer>();
      for (int n = random.nextInt(9); n > 0; n--) layers.add(new BannerPatternLayers.Layer(pick(patterns), pick(DyeColor.values())));
      stack.set(DataComponents.BANNER_PATTERNS, new BannerPatternLayers(layers));
    }
    if (stack.is(Items.SHIELD) && one(4)) stack.set(DataComponents.BASE_COLOR, pick(DyeColor.values()));
    if (stack.is(Items.WRITTEN_BOOK) && !one(12))
      stack.set(DataComponents.WRITTEN_BOOK_CONTENT, new WrittenBookContent(Filterable.passThrough("T" + random.nextInt(9)), "A", random.nextInt(4), List.of(Filterable.passThrough(Component.literal("page"))), one(2)));
    if ((stack.is(Items.FILLED_MAP) && !one(12)) || one(300)) stack.set(DataComponents.MAP_ID, new MapId(random.nextInt(10)));
    if (stack.has(DataComponents.POTION_CONTENTS) && !one(6)) stack.set(DataComponents.POTION_CONTENTS, new PotionContents(pick(potions)));
    if (stack.has(DataComponents.BUNDLE_CONTENTS) && one(2)) stack.set(DataComponents.BUNDLE_CONTENTS, new BundleContents(List.of(ItemStackTemplate.fromNonEmptyStack(stack("stick", 1 + random.nextInt(9))))));
    if (BuiltInRegistries.ITEM.getKey(stack.getItem()).getPath().endsWith("shulker_box") && one(2)) stack.set(DataComponents.CONTAINER, ItemContainerContents.fromItems(List.of(stack("dirt", 5))));
    if (one(30) || (stack.is(net.minecraft.tags.ItemTags.CAULDRON_CAN_REMOVE_DYE) && one(2))) stack.set(DataComponents.DYED_COLOR, new DyedItemColor(random.nextInt(1 << 24)));
    if (one(3)) stack.setCount(1 + random.nextInt(Math.min(5, stack.getMaxStackSize())));
    return stack;
  }

  static ItemStack taken(Ingredient ingredient) { return new ItemStack(pick(ingredient.items().toList())); }

  /** The filled cells of a grid that `recipe` takes, unless a component of them forbids it: `{width, stacks}`, 0 for any order. */
  static Object[] cells(CraftingRecipe recipe) throws Exception {
    var out = new ArrayList<ItemStack>();
    if (recipe instanceof ShapedRecipe shaped) {
      int width = shaped.getWidth();
      boolean mirror = one(4);
      var ingredients = shaped.getIngredients();
      for (int i = 0; i < ingredients.size(); i++)
        out.add(ingredients.get(mirror ? i / width * width + width - 1 - i % width : i).map(CraftingOracle::taken).orElse(ItemStack.EMPTY));
      return new Object[] {width, out};
    }
    int more = random.nextInt(4);
    if (recipe instanceof ShapelessRecipe shapeless) for (var ingredient : ingredients(shapeless)) out.add(taken(ingredient.get()));
    else if (recipe instanceof TransmuteRecipe || recipe instanceof DyeRecipe || recipe instanceof ImbueRecipe) {
      var ingredients = recipe.placementInfo().ingredients();
      if (recipe instanceof ImbueRecipe) { for (var i : ingredients) out.add(taken(i)); return new Object[] {3, out}; }
      out.add(taken(ingredients.get(0)));
      int most = recipe instanceof DyeRecipe ? 4 : ingredients.size() - 1;
      for (int n = 1 + random.nextInt(most); n > 0; n--) out.add(taken(ingredients.get(1)));
    } else if (recipe instanceof DecoratedPotRecipe) {
      for (int i = 0; i < 9; i++) out.add(i % 2 == 0 ? ItemStack.EMPTY : ofTag("decorated_pot_ingredients"));
      return new Object[] {3, out};
    } else if (recipe instanceof MapExtendingRecipe) {
      for (int i = 0; i < 9; i++) out.add(i == 4 ? of("filled_map") : of("paper"));
      return new Object[] {3, out};
    } else if (recipe instanceof FireworkRocketRecipe) {
      out.add(of("paper"));
      for (int n = 1 + random.nextInt(3); n > 0; n--) out.add(of("gunpowder"));
      for (; more > 0; more--) out.add(of("firework_star"));
    } else if (recipe instanceof FireworkStarRecipe) {
      out.add(of("gunpowder"));
      for (int n = 1 + random.nextInt(3); n > 0; n--) out.add(dye());
      if (one(2)) out.add(of("diamond"));
      if (one(2)) out.add(of("glowstone_dust"));
      if (one(2)) out.add(one(3) ? ofTag("skulls") : of(pick(new String[] {"feather", "fire_charge", "gold_nugget"})));
    } else if (recipe instanceof FireworkStarFadeRecipe) {
      out.add(of("firework_star"));
      for (; more >= 0; more--) out.add(dye());
    } else if (recipe instanceof BookCloningRecipe) {
      out.add(of("written_book"));
      for (; more >= 0; more--) out.add(of("writable_book"));
    } else if (recipe instanceof BannerDuplicateRecipe) {
      var colour = pick(DyeColor.values()).getSerializedName() + "_banner";
      out.add(of(colour));
      out.add(one(8) ? ofTag("banners") : of(colour));
    } else if (recipe instanceof ShieldDecorationRecipe) {
      out.add(ofTag("banners"));
      out.add(of("shield"));
    } else if (recipe instanceof RepairItemRecipe) {
      ItemStack item;
      do item = new ItemStack(pick(every)); while (!item.isDamageableItem());
      out.add(item);
      out.add(item.copy());
    } else throw new AssertionError("No grid for " + recipe.getClass());
    return new Object[] {0, out};
  }

  /** `recipe`'s stacks somewhere in a grid of `size` cells a side, now and then spoilt; null when they do not fit. */
  @SuppressWarnings("unchecked")
  static List<ItemStack> grid(CraftingRecipe recipe, int size) throws Exception {
    var cells = cells(recipe);
    int width = (int) cells[0];
    var stacks = ((List<ItemStack>) cells[1]).stream().map(CraftingOracle::dressed).collect(Collectors.toList());
    var grid = new ArrayList<>(Collections.nCopies(size * size, ItemStack.EMPTY));
    if (width == 0) {
      if (stacks.size() > grid.size()) return null;
      for (int i = 0; i < stacks.size(); i++) grid.set(i, stacks.get(i));
      Collections.shuffle(grid, random);
    } else {
      int height = stacks.size() / width;
      if (width > size || height > size) return null;
      int left = random.nextInt(size - width + 1), top = random.nextInt(size - height + 1);
      for (int i = 0; i < stacks.size(); i++) grid.set((top + i / width) * size + left + i % width, stacks.get(i));
    }
    if (one(6)) {
      int cell = random.nextInt(grid.size());
      grid.set(cell, switch (random.nextInt(4)) {
        case 0 -> ItemStack.EMPTY;
        case 1 -> dressed(new ItemStack(pick(every)));
        case 2 -> dressed(dye());
        default -> grid.get(random.nextInt(grid.size())).copy();
      });
    }
    return grid;
  }

  static String hex(ItemStack stack) { return stack.isEmpty() ? "" : RecipeBookOracle.hex(ItemStack.STREAM_CODEC, stack); }
  static JsonArray hexes(Iterable<ItemStack> stacks) { var out = new JsonArray(); for (var stack : stacks) out.add(hex(stack)); return out; }

  static Maps world(sun.misc.Unsafe unsafe, RecipeManager manager) throws Exception {
    var world = (Maps) unsafe.allocateInstance(Maps.class);
    world.recipes = manager; world.maps = new HashMap<>(); world.next = 1000;
    return world;
  }

  static void set(MenuPlayer player, String name, Object value) throws Exception {
    var field = net.minecraft.world.entity.player.Player.class.getDeclaredField(name);
    field.setAccessible(true); field.set(player, value);
  }

  static JsonArray held(net.minecraft.world.entity.player.Inventory inventory) {
    var out = new JsonArray();
    for (int i = 0; i <= 40; i++) out.add(i < 36 || i == 40 ? hex(inventory.getItem(i)) : "");
    return out;
  }

  static JsonArray inputs(AbstractCraftingMenu menu) {
    return hexes(menu.getInputGridSlots().stream().map(Slot::getItem).toList());
  }

  /** One click on the result of `grid`, or null when there is none to click. */
  static JsonObject click(sun.misc.Unsafe unsafe, RecipeManager manager, List<ItemStack> grid) throws Exception {
    var world = world(unsafe, manager);
    var player = (MenuPlayer) unsafe.allocateInstance(Quiet.class);
    player.world = world; player.dropped = new ArrayList<>();
    var abilities = new net.minecraft.world.entity.player.Abilities(); abilities.instabuild = one(5);
    set(player, "abilities", abilities);
    var inventory = new net.minecraft.world.entity.player.Inventory(player, new net.minecraft.world.entity.EntityEquipment());
    set(player, "inventory", inventory);
    var menu = grid.size() == 9 ? new TableMenuClickOracle.Table(inventory, player) : new Menu(inventory, player);
    var slots = menu.getInputGridSlots();
    for (int i = 0; i < grid.size(); i++) slots.get(i).set(grid.get(i).copy());
    var result = menu.getSlot(0).getItem().copy();
    // What a player can hold of it: a finished map.
    result.remove(DataComponents.MAP_POST_PROCESSING);
    int fill = switch (random.nextInt(3)) { case 0 -> 36; case 1 -> 33; default -> random.nextInt(20); };
    for (int i = 0; i < fill; i++) {
      var stack = one(3) && !result.isEmpty() ? result.copy() : dressed(new ItemStack(pick(every)));
      if (one(2)) stack.setCount(1 + random.nextInt(stack.getMaxStackSize()));
      inventory.setItem(fill == 36 ? i : random.nextInt(36), stack);
    }
    if (one(5)) inventory.setItem(40, stack("stick", 3));
    if (one(3)) {
      var bundle = of(one(2) ? "bundle" : "red_bundle");
      if (!one(3)) bundle.set(DataComponents.BUNDLE_CONTENTS, new BundleContents(List.of(ItemStackTemplate.fromNonEmptyStack(stack("stick", 1 + random.nextInt(64))))));
      menu.setCarried(bundle);
    } else if (one(3)) {
      var stack = one(4) ? stack("stone", 3) : result.copy();
      if (!stack.isEmpty()) stack.setCount(1 + random.nextInt(stack.getMaxStackSize()));
      menu.setCarried(stack);
    }
    var row = new JsonObject();
    row.addProperty("creative", abilities.instabuild);
    row.add("grid", inputs(menu)); row.add("inventory", held(inventory)); row.addProperty("carried", hex(menu.getCarried()));
    var action = pick(new ContainerInput[] {ContainerInput.PICKUP, ContainerInput.PICKUP, ContainerInput.PICKUP, ContainerInput.QUICK_MOVE, ContainerInput.QUICK_MOVE, ContainerInput.SWAP, ContainerInput.THROW, ContainerInput.CLONE});
    int button = action == ContainerInput.SWAP ? (one(6) ? 40 : random.nextInt(9)) : action == ContainerInput.CLONE ? 2 : random.nextInt(2);
    row.addProperty("action", action.name().toLowerCase(Locale.ROOT)); row.addProperty("button", button);
    menu.clicked(0, button, action, player);
    var after = new JsonObject();
    after.add("grid", inputs(menu)); after.add("inventory", held(inventory)); after.addProperty("carried", hex(menu.getCarried()));
    after.add("dropped", hexes(player.dropped));
    after.addProperty("result", hex(menu.getSlot(0).getItem()));
    row.add("after", after);
    return row;
  }

  public static void main(String[] args) throws Exception {
    lookup = RecipeBookOracle.load();
    var manager = new RecipeManager(lookup);
    manager.finalizeRecipeLoading(FeatureFlags.VANILLA_SET);
    every = BuiltInRegistries.ITEM.listElements().filter(i -> i.value() != Items.AIR).map(i -> (Holder<Item>) i).toList();
    enchantments = RecipeBookOracle.registries.lookupOrThrow(Registries.ENCHANTMENT).listElements().map(e -> (Holder<Enchantment>) e).toList();
    patterns = RecipeBookOracle.registries.lookupOrThrow(Registries.BANNER_PATTERN).listElements().map(e -> (Holder<BannerPattern>) e).toList();
    potions = BuiltInRegistries.POTION.listElements().map(p -> (Holder<Potion>) p).toList();
    var field = sun.misc.Unsafe.class.getDeclaredField("theUnsafe"); field.setAccessible(true);
    var unsafe = (sun.misc.Unsafe) field.get(null);
    var world = world(unsafe, manager);
    var recipes = manager.getRecipes().stream().filter(r -> r.value() instanceof CraftingRecipe).toList();
    var made = new HashMap<String, Integer>();
    var grids = new JsonArray(); var clicks = new JsonArray();
    for (var holder : recipes) {
      var recipe = (CraftingRecipe) holder.value();
      boolean ordinary = recipe instanceof ShapedRecipe || recipe instanceof ShapelessRecipe;
      int times = ordinary ? 14 : recipe instanceof TransmuteRecipe ? 60 : recipe instanceof BannerDuplicateRecipe ? 40 : 700;
      for (int n = 0; n < times; n++) {
        var grid = grid(recipe, one(4) ? 2 : 3);
        if (grid == null) continue;
        var input = CraftingInput.of(grid.size() == 4 ? 2 : 3, grid.size() == 4 ? 2 : 3, grid);
        var found = manager.getRecipeFor(RecipeType.CRAFTING, input, world);
        var row = new JsonArray();
        row.add(hexes(grid));
        if (found.isPresent()) {
          var result = found.get().value().assemble(input);
          var name = found.get().id().identifier().toString();
          row.add(name); row.add(hex(result));
          if (!result.isEmpty()) made.merge(name, 1, Integer::sum);
          // What stays, by the cell of the trimmed grid that holds it.
          row.add(input.isEmpty() ? new JsonArray() : hexes(found.get().value().getRemainingItems(input)));
        }
        grids.add(row);
        if (n % (ordinary ? 7 : 4) == 0) clicks.add(click(unsafe, manager, grid));
      }
    }
    var shadowed = Set.of("minecraft:firework_rocket_simple", "minecraft:decorated_pot_simple");
    for (var holder : recipes)
      if (System.getProperty("valimc.tag_pack") == null && made.getOrDefault(holder.id().identifier().toString(), 0) < 2 && !shadowed.contains(holder.id().identifier().toString())) throw new AssertionError("Never made: " + holder.id());
    var gson = new Gson();
    Files.writeString(Path.of(args[0]), gson.toJson(grids));
    Files.writeString(Path.of(args[1]), gson.toJson(clicks));
    System.out.println("PASS: " + grids.size() + " grids for " + recipes.size() + " recipes, " + made.values().stream().mapToInt(i -> i).sum() + " that make something, and " + clicks.size() + " clicks on a result");
  }
}
