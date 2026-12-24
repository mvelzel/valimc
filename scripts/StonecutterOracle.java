import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.*;
import net.minecraft.core.component.DataComponents;
import net.minecraft.core.registries.*;
import net.minecraft.network.chat.Component;
import net.minecraft.network.protocol.game.ClientboundUpdateRecipesPacket;
import net.minecraft.resources.*;
import net.minecraft.stats.*;
import net.minecraft.world.flag.FeatureFlags;
import net.minecraft.world.inventory.*;
import net.minecraft.world.item.*;
import net.minecraft.world.item.component.*;
import net.minecraft.world.item.crafting.*;

/**
 * The stonecutter by vanilla's own menu (VMC-034p): random clicks and buttons
 * with what they leave, count and name, and the packet that tells a client
 * what the work blocks take and a stonecutter shows.
 *
 *     StonecutterOracle TRACES PACKET
 */
public class StonecutterOracle extends PlayerCraftingOracle {
  static class Rustling extends MenuWorld {
    @Override public net.minecraft.util.RandomSource getRandom() { return net.minecraft.util.RandomSource.create(1); }
  }

  /** A player that notes what its clicks count, name and throw. */
  static class Noted extends MenuPlayer {
    List<String> notes; List<Boolean> thrown;
    @Override public void playSound(net.minecraft.sounds.SoundEvent sound, float volume, float pitch) {}
    @Override public boolean canDropItems() { return true; }
    @Override public boolean isSpectator() { return false; }
    @Override public boolean isCreative() { return getAbilities().instabuild; }
    @Override public void awardStat(Stat<?> stat, int amount) {
      if (stat.getType() == Stats.ITEM_CRAFTED && amount != 0) notes.add(BuiltInRegistries.ITEM.getKey((Item) stat.getValue()) + " " + amount);
    }
    @Override public void triggerRecipeCrafted(RecipeHolder<?> recipe, List<ItemStack> stacks) {
      notes.add(recipe.id().identifier() + " of " + stacks.stream().map(StonecutterOracle::hex).toList());
    }
    @Override public int awardRecipes(Collection<RecipeHolder<?>> recipes) { return 0; }
    @Override public net.minecraft.world.entity.item.ItemEntity drop(ItemStack stack, boolean fromHand, net.minecraft.util.Prediction prediction) {
      if (!stack.isEmpty()) { dropped.add(stack.copy()); thrown.add(fromHand); }
      return null;
    }
  }

  static final Random random = new Random(3416);
  static boolean one(int in) { return random.nextInt(in) == 0; }
  static <T> T pick(List<T> of) { return of.get(random.nextInt(of.size())); }
  static String hex(ItemStack stack) { return stack.isEmpty() ? "" : RecipeBookOracle.hex(ItemStack.STREAM_CODEC, stack); }

  static List<Item> every, stones;

  static ItemStack some(Item item) {
    var stack = new ItemStack(item);
    stack.setCount(1 + random.nextInt(one(3) ? stack.getMaxStackSize() : Math.min(4, stack.getMaxStackSize())));
    if (one(8)) stack.set(DataComponents.CUSTOM_NAME, Component.literal("Named"));
    return stack;
  }

  static ItemStack some() {
    if (one(12)) {
      var bundle = new ItemStack(Items.BUNDLE);
      if (one(2)) bundle.set(DataComponents.BUNDLE_CONTENTS, new BundleContents(List.of(ItemStackTemplate.fromNonEmptyStack(new ItemStack(Items.STICK, 1 + random.nextInt(64))))));
      return bundle;
    }
    return some(one(4) ? pick(every) : pick(stones));
  }

  static void set(MenuPlayer player, String name, Object value) throws Exception {
    var field = net.minecraft.world.entity.player.Player.class.getDeclaredField(name);
    field.setAccessible(true); field.set(player, value);
  }

  static JsonArray slots(StonecutterMenu menu, net.minecraft.world.entity.player.Inventory inventory) {
    var out = new JsonArray();
    for (var slot : menu.slots) out.add(hex(slot.getItem()));
    out.add(hex(inventory.getItem(40)));
    return out;
  }

  static JsonObject trace(sun.misc.Unsafe unsafe, RecipeManager manager) throws Exception {
    var world = (MenuWorld) unsafe.allocateInstance(Rustling.class);
    world.recipes = manager;
    var player = (Noted) unsafe.allocateInstance(Noted.class);
    player.world = world;
    var abilities = new net.minecraft.world.entity.player.Abilities(); abilities.instabuild = one(6);
    set(player, "abilities", abilities);
    var inventory = new net.minecraft.world.entity.player.Inventory(player, new net.minecraft.world.entity.EntityEquipment());
    set(player, "inventory", inventory);
    boolean full = one(3);
    for (int i = 0; i < 36; i++) if (full || i < 9 || one(4)) inventory.setItem(i, some());
    if (one(4)) inventory.setItem(40, some());
    var menu = new StonecutterMenu(1, inventory);
    var trace = new JsonObject();
    trace.addProperty("creative", abilities.instabuild);
    if (!one(4)) menu.getSlot(0).set(some(pick(stones)));
    trace.add("before", slots(menu, inventory));
    var steps = new JsonArray();
    for (int n = 0; n < 40; n++) {
      player.dropped = new ArrayList<>(); player.thrown = new ArrayList<>(); player.notes = new ArrayList<>();
      var step = new JsonObject();
      int shown = menu.getNumberOfVisibleRecipes();
      // Mostly there is a stone to cut, and a recipe chosen for it.
      if (shown > 0 && (one(5) || (menu.getSelectedRecipeIndex() < 0 && !one(4)))) {
        int button = one(10) ? pick(List.of(-1, shown, shown + 3)) : random.nextInt(shown);
        step.addProperty("action", "button"); step.addProperty("slot", button); step.addProperty("button", 0);
        menu.clickMenuButton(player, button);
      } else {
        int kind = random.nextInt(24);
        var action = kind < 9 ? ContainerInput.PICKUP : kind < 15 ? ContainerInput.QUICK_MOVE : kind < 18 ? ContainerInput.SWAP : kind < 21 ? ContainerInput.THROW : kind < 23 ? ContainerInput.PICKUP_ALL : ContainerInput.CLONE;
        int where = random.nextInt(8);
        int slot = where < 1 ? 0 : where < 5 ? 1 : one(30) ? -999 : where < 7 ? 29 + random.nextInt(9) : 2 + random.nextInt(27);
        if (slot < 0) action = ContainerInput.PICKUP;
        int button = action == ContainerInput.SWAP ? (one(6) ? 40 : random.nextInt(9)) : action == ContainerInput.CLONE ? 2 : random.nextInt(2);
        step.addProperty("action", action.name().toLowerCase(Locale.ROOT)); step.addProperty("slot", slot); step.addProperty("button", button);
        menu.clicked(slot, button, action, player);
      }
      step.addProperty("index", menu.getSelectedRecipeIndex()); step.addProperty("shown", menu.getNumberOfVisibleRecipes());
      step.add("slots", slots(menu, inventory)); step.addProperty("carried", hex(menu.getCarried()));
      var dropped = new JsonArray();
      for (int i = 0; i < player.dropped.size(); i++) {
        var row = new JsonArray(); row.add(hex(player.dropped.get(i))); row.add(player.thrown.get(i)); dropped.add(row);
      }
      step.add("dropped", dropped);
      var notes = new JsonArray(); player.notes.forEach(notes::add); step.add("notes", notes);
      steps.add(step);
    }
    trace.add("steps", steps);
    return trace;
  }

  /** The packet with its sets and their items in order, which vanilla leaves to its hash maps. */
  static String packet(RecipeManager manager) throws Exception {
    var make = RecipePropertySet.class.getDeclaredConstructor(Set.class); make.setAccessible(true);
    var items = RecipePropertySet.class.getDeclaredField("items"); items.setAccessible(true);
    var sets = new TreeMap<ResourceKey<RecipePropertySet>, RecipePropertySet>(Comparator.comparing(k -> k.identifier().toString()));
    for (var entry : manager.getSynchronizedItemProperties().entrySet()) {
      @SuppressWarnings("unchecked") var held = new ArrayList<>((Set<Holder<Item>>) items.get(entry.getValue()));
      held.sort(Comparator.comparingInt(h -> BuiltInRegistries.ITEM.getId(h.value())));
      sets.put(entry.getKey(), make.newInstance(new LinkedHashSet<>(held)));
    }
    return RecipeBookOracle.hex(ClientboundUpdateRecipesPacket.STREAM_CODEC, new ClientboundUpdateRecipesPacket(sets, manager.getSynchronizedStonecutterRecipes()));
  }

  public static void main(String[] args) throws Exception {
    var lookup = RecipeBookOracle.load(); // Boots the game before RecipeManager's class loads.
    var manager = new RecipeManager(lookup);
    manager.finalizeRecipeLoading(FeatureFlags.VANILLA_SET);
    every = BuiltInRegistries.ITEM.stream().filter(i -> i != Items.AIR).toList();
    stones = every.stream().filter(i -> manager.stonecutterRecipes().acceptsInput(new ItemStack(i))).toList();
    var field = sun.misc.Unsafe.class.getDeclaredField("theUnsafe"); field.setAccessible(true);
    var unsafe = (sun.misc.Unsafe) field.get(null);
    var traces = new JsonArray(); int cuts = 0;
    for (int n = 0; n < 1000; n++) {
      var trace = trace(unsafe, manager);
      for (var step : trace.getAsJsonArray("steps")) if (!step.getAsJsonObject().getAsJsonArray("notes").isEmpty()) cuts++;
      traces.add(trace);
    }
    if (cuts < 1500) throw new AssertionError("Only " + cuts + " clicks cut something");
    Files.writeString(Path.of(args[0]), new Gson().toJson(traces));
    Files.writeString(Path.of(args[1]), packet(manager));
    System.out.println("PASS: " + traces.size() + " traces of 40 steps at a stonecutter, " + cuts + " of which cut, and " + stones.size() + " stones");
  }
}
