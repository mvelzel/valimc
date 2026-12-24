import com.google.gson.*;
import it.unimi.dsi.fastutil.objects.*;
import java.nio.file.*;
import java.util.*;
import java.util.stream.*;
import net.minecraft.core.*;
import net.minecraft.core.component.DataComponents;
import net.minecraft.core.registries.*;
import net.minecraft.network.chat.Component;
import net.minecraft.world.*;
import net.minecraft.world.entity.player.*;
import net.minecraft.world.flag.FeatureFlags;
import net.minecraft.world.inventory.*;
import net.minecraft.world.item.*;
import net.minecraft.world.item.crafting.*;

/**
 * Clicks on recipes in the recipe book, by vanilla's own menus (VMC-033i):
 * random inventories and grids, then one to four placements after each other,
 * plain and with shift, survival and creative. Each step has the slots, what
 * was thrown out, whether the recipe became a ghost, and the order in which
 * vanilla's identity hashes made it try the items.
 *
 *     RecipePlacementOracle OUT
 */
public class RecipePlacementOracle extends PlayerCraftingOracle {
  static class Own extends InventoryMenu {
    Own(Inventory inventory, Player player) { super(inventory, false, player); }
    @Override public void slotsChanged(Container container) {}
  }

  static class Table extends CraftingMenu {
    Table(Inventory inventory) { super(17, inventory); }
    @Override public void slotsChanged(Container container) {}
    @Override public void finishPlacingRecipe(net.minecraft.server.level.ServerLevel level, RecipeHolder<CraftingRecipe> recipe) {}
  }

  static final String[] MENUS = {"inventory", "table", "smelting", "blasting", "smoking"};
  static final RandomSource random = new Random(33);

  /** A small seeded generator, so that the cases stay the same. */
  static class Random implements RandomSource {
    final java.util.Random of;
    Random(long seed) { of = new java.util.Random(seed); }
    public int below(int n) { return of.nextInt(n); }
  }
  interface RandomSource { int below(int n); }

  static RecipeBookMenu menu(String kind, Inventory inventory, Container container) {
    var data = new SimpleContainerData(4);
    return switch (kind) {
      case "inventory" -> new Own(inventory, inventory.player);
      case "table" -> new Table(inventory);
      case "smelting" -> new FurnaceMenu(17, inventory, container, data);
      case "blasting" -> new BlastFurnaceMenu(17, inventory, container, data);
      default -> new SmokerMenu(17, inventory, container, data);
    };
  }

  static List<Slot> grid(RecipeBookMenu menu) {
    return menu instanceof AbstractCraftingMenu crafting ? crafting.getInputGridSlots() : List.of(menu.getSlot(0), menu.getSlot(1), menu.getSlot(2));
  }

  static Player player(MenuWorld world, boolean creative) throws Exception {
    var field = sun.misc.Unsafe.class.getDeclaredField("theUnsafe");
    field.setAccessible(true);
    var player = (MenuPlayer) ((sun.misc.Unsafe) field.get(null)).allocateInstance(MenuPlayer.class);
    player.world = world;
    player.dropped = new ArrayList<>();
    var abilities = new Abilities();
    abilities.instabuild = creative;
    field = Player.class.getDeclaredField("abilities");
    field.setAccessible(true);
    field.set(player, abilities);
    field = Player.class.getDeclaredField("inventory");
    field.setAccessible(true);
    field.set(player, new Inventory(player, new net.minecraft.world.entity.EntityEquipment()));
    return player;
  }

  /** A stack of `item`, now and then one that no recipe takes, or one with a component of its own. */
  static ItemStack some(Holder<Item> item) {
    var stack = new ItemStack(item);
    int limit = stack.getMaxStackSize();
    stack.setCount(switch (random.below(4)) { case 0 -> 1; case 1 -> limit; case 2 -> 1 + random.below(Math.min(4, limit)); default -> 1 + random.below(limit); });
    switch (random.below(14)) {
      case 0 -> stack.set(DataComponents.CUSTOM_NAME, Component.literal("Named"));
      case 1 -> stack.set(DataComponents.ENCHANTMENT_GLINT_OVERRIDE, true);
      case 2 -> { if (stack.isDamageableItem()) stack.setDamageValue(random.below(3)); }
      default -> {}
    }
    return stack;
  }

  static String hex(ItemStack stack) { return stack.isEmpty() ? "" : RecipeBookOracle.hex(ItemStack.STREAM_CODEC, stack); }

  static JsonObject held(Inventory inventory) {
    var out = new JsonObject();
    for (int i = 0; i <= 40; i++) if ((i < 36 || i == 40) && !inventory.getItem(i).isEmpty()) out.addProperty("" + i, hex(inventory.getItem(i)));
    return out;
  }

  static JsonArray cells(RecipeBookMenu menu) {
    var out = new JsonArray();
    for (var slot : grid(menu)) out.add(hex(slot.getItem()));
    return out;
  }

  @SuppressWarnings("unchecked")
  static JsonArray order(Inventory inventory, RecipeBookMenu menu) throws Exception {
    var contents = new StackedItemContents();
    inventory.fillStackedContents(contents);
    menu.fillCraftSlotsStackedContents(contents);
    var field = StackedItemContents.class.getDeclaredField("raw");
    field.setAccessible(true);
    var out = new JsonArray();
    for (var entry : Reference2IntMaps.fastIterable(((StackedContents<Holder<Item>>) field.get(contents)).amounts))
      out.add(BuiltInRegistries.ITEM.getId(entry.getKey().value()));
    return out;
  }

  public static void main(String[] args) throws Exception {
    var lookup = RecipeBookOracle.load();
    var manager = new RecipeManager(lookup);
    manager.finalizeRecipeLoading(FeatureFlags.VANILLA_SET);
    var field = sun.misc.Unsafe.class.getDeclaredField("theUnsafe");
    field.setAccessible(true);
    var world = (MenuWorld) ((sun.misc.Unsafe) field.get(null)).allocateInstance(MenuWorld.class);
    world.recipes = manager;
    var types = Map.of("inventory", RecipeType.CRAFTING, "table", RecipeType.CRAFTING, "smelting", RecipeType.SMELTING, "blasting", RecipeType.BLASTING, "smoking", RecipeType.SMOKING);
    var byMenu = new HashMap<String, List<RecipeHolder<?>>>();
    for (var kind : MENUS)
      byMenu.put(kind, manager.getLearnableRecipes().stream().filter(r -> r.value().getType() == types.get(kind)).collect(Collectors.toList()));
    var every = BuiltInRegistries.ITEM.listElements().filter(i -> i.value() != Items.AIR).map(i -> (Holder<Item>) i).toList();
    var out = new JsonArray();
    int steps = 0, ghosts = 0, thrown = 0, same = 0;
    for (int n = 0; n < 6000; n++) {
      var kind = MENUS[n % 7 < 2 ? 0 : n % 7 < 4 ? 1 : n % 7 - 2];
      var recipes = byMenu.get(kind);
      var recipe = recipes.get(random.below(recipes.size()));
      // A recipe of the inventory's own grid fits it, but for a few.
      while (kind.equals("inventory") && random.below(20) > 0 && recipe.value().placementInfo().ingredients().size() > 4) recipe = recipes.get(random.below(recipes.size()));
      boolean creative = random.below(4) == 0;
      var player = player(world, creative);
      var inventory = player.getInventory();
      inventory.setSelectedSlot(random.below(9));
      var ingredients = recipe.value().placementInfo().ingredients();
      int fill = random.below(3) == 0 ? 36 : 4 + random.below(20);
      for (int i = 0; i < fill; i++) {
        int slot = fill == 36 ? i : random.below(36);
        var choices = ingredients.get(random.below(ingredients.size())).items().toList();
        inventory.setItem(slot, some(random.below(4) > 0 ? choices.get(random.below(choices.size())) : every.get(random.below(every.size()))));
      }
      if (random.below(5) == 0) inventory.setItem(40, some(ingredients.getFirst().items().findFirst().get()));
      var container = new SimpleContainer(3);
      var menu = menu(kind, inventory, container);
      if (random.below(2) == 0)
        for (var slot : grid(menu)) if (random.below(2) == 0) {
          var choices = ingredients.get(random.below(ingredients.size())).items().toList();
          slot.set(some(random.below(3) > 0 ? choices.get(random.below(choices.size())) : every.get(random.below(every.size()))));
        }
      var row = new JsonObject();
      row.addProperty("menu", kind);
      row.addProperty("creative", creative);
      row.addProperty("selected", inventory.getSelectedSlot());
      row.add("inventory", held(inventory));
      row.add("grid", cells(menu));
      var placements = new JsonArray();
      boolean all = random.below(3) == 0;
      for (int step = 1 + random.below(4); step > 0; step--) {
        var o = new JsonObject();
        o.addProperty("recipe", recipe.id().identifier().toString());
        o.addProperty("all", all);
        o.add("order", order(inventory, menu));
        ((MenuPlayer) player).dropped.clear();
        var before = held(inventory).toString() + cells(menu);
        var action = menu.handlePlacement(all, creative, recipe, world, inventory);
        boolean ghost = action == RecipeBookMenu.PostPlaceAction.PLACE_GHOST_RECIPE;
        o.addProperty("ghost", ghost);
        o.add("inventory", held(inventory));
        o.add("grid", cells(menu));
        var dropped = new JsonArray();
        for (var stack : ((MenuPlayer) player).dropped) dropped.add(hex(stack));
        o.add("dropped", dropped);
        placements.add(o);
        steps++;
        if (ghost) ghosts++;
        if (!dropped.isEmpty()) thrown++;
        if (before.equals(held(inventory).toString() + cells(menu))) same++;
        if (random.below(4) == 0) recipe = recipes.get(random.below(recipes.size()));
        all = random.below(3) == 0;
      }
      row.add("steps", placements);
      out.add(row);
    }
    if (ghosts < 500 || thrown < 30 || same < 500) throw new AssertionError("The cases reach too little: " + ghosts + " " + thrown + " " + same);
    Files.writeString(Path.of(args[0]), new Gson().toJson(out));
    System.out.println("PASS: " + steps + " placements by vanilla's menus: " + ghosts + " ghosts, " + thrown + " that throw something out, " + same + " that change nothing");
  }
}
