import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.*;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.world.entity.EntityEquipment;
import net.minecraft.world.entity.player.*;
import net.minecraft.world.inventory.*;
import net.minecraft.world.item.*;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.block.CrafterBlock;
import net.minecraft.world.level.block.entity.CrafterBlockEntity;
import net.minecraft.world.level.block.entity.HopperBlockEntity;
import net.minecraft.world.level.block.state.BlockState;

/**
 * Crafters as vanilla gives them (VMC-032c6e). `craft OUT` runs scripts through
 * a real `CrafterBlockEntity` and `CrafterBlock.dispenseFrom`: grid stacks,
 * slot toggles (`setSlotState`), hopper inserts (`HopperBlockEntity.addItem`,
 * the smart distribution), crafts into a hopper in front or out of the front,
 * and `serverTick`; after each step it records the grid, the disabled slots,
 * the comparator signal, the crafting ticks and state, the items spawned, the
 * level events and the front hopper's slots. `clicks OUT` records pickups,
 * shift-clicks and number swaps in a real `CrafterMenu` with disabled slots,
 * and the menu type.
 */
public class CrafterOracle {
  static sun.misc.Unsafe unsafe;
  static final BlockPos FRONT = BlockPos.ZERO.east();

  static class World extends CampfireOracle.World {
    CrafterBlockEntity crafter; HopperBlockEntity hopper; List<int[]> events;
    private World() { super(); }
    @Override public BlockState getBlockState(BlockPos pos) {
      if (pos.equals(BlockPos.ZERO)) return state;
      if (pos.equals(FRONT) && hopper != null) return hopper.getBlockState();
      return Blocks.AIR.defaultBlockState();
    }
    @Override public net.minecraft.world.level.block.entity.BlockEntity getBlockEntity(BlockPos pos) {
      if (pos.equals(BlockPos.ZERO)) return crafter;
      if (pos.equals(FRONT)) return hopper;
      return null;
    }
    @Override public boolean setBlock(BlockPos pos, BlockState next, int flags, int limit) {
      if (pos.equals(BlockPos.ZERO)) { state = next; crafter.setBlockState(next); }
      return true;
    }
    @Override public void levelEvent(net.minecraft.world.entity.Entity source, int type, BlockPos pos, int data) {
      events.add(new int[]{type, data});
    }
    @Override public List<net.minecraft.world.entity.Entity> getEntities(net.minecraft.world.entity.Entity except, net.minecraft.world.phys.AABB box, java.util.function.Predicate<? super net.minecraft.world.entity.Entity> filter) {
      return List.of();
    }
    @Override public <T extends net.minecraft.world.entity.Entity> List<T> getEntities(net.minecraft.world.level.entity.EntityTypeTest<net.minecraft.world.entity.Entity, T> type, net.minecraft.world.phys.AABB box, java.util.function.Predicate<? super T> filter) {
      return List.of();
    }
  }

  static JsonElement stack(ItemStack stack) {
    if (stack.isEmpty()) return JsonNull.INSTANCE;
    var row = new JsonArray(); row.add(CampfireOracle.id(stack.getItem())); row.add(stack.getCount());
    if (!ItemStack.matches(stack, new ItemStack(stack.getItem(), stack.getCount()))) throw new AssertionError("Unexpected stack " + stack);
    return row;
  }

  static ItemStack item(String name, int count) {
    return new ItemStack(BuiltInRegistries.ITEM.getValue(net.minecraft.resources.Identifier.parse("minecraft:" + name)), count);
  }

  static JsonArray op(Object... parts) {
    var out = new JsonArray();
    for (var p : parts) {
      if (p instanceof String s) out.add(s);
      else if (p instanceof Integer n) out.add(n);
      else if (p instanceof Boolean b) out.add(b);
    }
    return out;
  }

  static JsonArray script(JsonArray... ops) { var out = new JsonArray(); for (var o : ops) out.add(o); return out; }

  static JsonArray scripts() {
    var out = new JsonArray();
    // A crafting table into the hopper in front, then out of the front; the
    // crafting state for six ticks.
    out.add(script(op("set", 0, "oak_planks", 2), op("set", 1, "oak_planks", 2), op("set", 3, "oak_planks", 2), op("set", 4, "oak_planks", 2),
        op("front", "hopper"), op("craft"), op("tick", 3), op("tick", 3), op("tick", 1), op("front", "none"), op("craft"), op("craft")));
    // A remainder (honey bottle to sugar) and a full front hopper: what does
    // not fit spawns; nothing crafts from dirt (1050).
    out.add(script(op("set", 4, "honey_bottle", 2), op("front", "hopper"), op("fill_front", "dirt", 64), op("craft"),
        op("set", 4, "dirt", 1), op("craft")));
    // Disabled slots and the hoppers' smart distribution; toggles on filled
    // slots do nothing; a disabled empty slot counts for the signal.
    out.add(script(op("toggle", 1, false), op("toggle", 7, false), op("hopper", "oak_planks", 20), op("toggle", 0, false),
        op("toggle", 1, true), op("hopper", "oak_planks", 3), op("hopper", "stick", 2), op("toggle", 8, false)));
    // Sticks from planks into a hopper that already holds some sticks.
    out.add(script(op("set", 2, "oak_planks", 64), op("set", 5, "oak_planks", 64), op("front", "hopper"), op("fill_front", "stick", 60),
        op("craft"), op("craft"), op("tick", 6)));
    return out;
  }

  static JsonArray crafts() throws Exception {
    var u = sun.misc.Unsafe.class.getDeclaredField("theUnsafe"); u.setAccessible(true); unsafe = (sun.misc.Unsafe) u.get(null);
    var server = (CampfireOracle.Server) unsafe.allocateInstance(CampfireOracle.Server.class);
    server.registries = new net.minecraft.server.ReloadableServerRegistries.Holder(CampfireOracle.lookup);
    server.random = net.minecraft.util.RandomSource.create(41);
    var dispense = CrafterBlock.class.getDeclaredMethod("dispenseFrom", BlockState.class, net.minecraft.server.level.ServerLevel.class, BlockPos.class);
    dispense.setAccessible(true);
    var ticksField = CrafterBlockEntity.class.getDeclaredField("craftingTicksRemaining"); ticksField.setAccessible(true);
    var cases = new JsonArray();
    for (var script : scripts()) {
      var world = (World) unsafe.allocateInstance(World.class);
      world.server = server; world.drops = new ArrayList<>(); world.events = new ArrayList<>();
      world.access = net.minecraft.core.RegistryAccess.fromRegistryOfRegistries(BuiltInRegistries.REGISTRY);
      world.state = Blocks.CRAFTER.defaultBlockState().setValue(BlockStateProperties_ORIENTATION(), FrontAndTop.EAST_UP);
      world.crafter = new CrafterBlockEntity(BlockPos.ZERO, world.state); world.crafter.setLevel(world);
      var states = new JsonArray();
      for (var element : script.getAsJsonArray()) {
        var o = element.getAsJsonArray();
        switch (o.get(0).getAsString()) {
          case "set" -> world.crafter.setItem(o.get(1).getAsInt(), item(o.get(2).getAsString(), o.get(3).getAsInt()));
          case "toggle" -> world.crafter.setSlotState(o.get(1).getAsInt(), o.get(2).getAsBoolean());
          case "hopper" -> {
            for (int i = 0; i < o.get(2).getAsInt(); i++)
              HopperBlockEntity.addItem(null, world.crafter, item(o.get(1).getAsString(), 1), Direction.UP);
          }
          case "front" -> {
            if (o.get(1).getAsString().equals("hopper")) {
              world.hopper = new HopperBlockEntity(FRONT, Blocks.HOPPER.defaultBlockState()); world.hopper.setLevel(world);
            } else world.hopper = null;
          }
          case "fill_front" -> { for (int i = 0; i < 5; i++) world.hopper.setItem(i, item(o.get(1).getAsString(), o.get(2).getAsInt())); }
          case "craft" -> dispense.invoke(Blocks.CRAFTER, world.state, world, BlockPos.ZERO);
          case "tick" -> { for (int i = 0; i < o.get(1).getAsInt(); i++) CrafterBlockEntity.serverTick(world, BlockPos.ZERO, world.state, world.crafter); }
          default -> throw new AssertionError("op " + o);
        }
        var row = new JsonObject();
        var slots = new JsonArray(); var disabled = new JsonArray();
        for (int i = 0; i < 9; i++) { slots.add(stack(world.crafter.getItem(i))); if (world.crafter.isSlotDisabled(i)) disabled.add(i); }
        row.add("slots", slots); row.add("disabled", disabled);
        row.addProperty("signal", world.crafter.getRedstoneSignal());
        row.addProperty("ticks", ticksField.getInt(world.crafter));
        row.addProperty("crafting", world.state.getValue(CrafterBlock.CRAFTING));
        var drops = new JsonArray(); for (var d : world.drops) drops.add(stack(d)); row.add("drops", drops); world.drops.clear();
        var events = new JsonArray(); for (var e : world.events) { var pair = new JsonArray(); pair.add(e[0]); pair.add(e[1]); events.add(pair); }
        row.add("events", events); world.events.clear();
        var front = new JsonArray();
        if (world.hopper != null) for (int i = 0; i < 5; i++) front.add(stack(world.hopper.getItem(i)));
        row.add("front", world.hopper == null ? JsonNull.INSTANCE : front);
        states.add(row);
      }
      var row = new JsonObject(); row.add("ops", script); row.add("states", states); cases.add(row);
    }
    return cases;
  }

  @SuppressWarnings("unchecked")
  static net.minecraft.world.level.block.state.properties.EnumProperty<FrontAndTop> BlockStateProperties_ORIENTATION() {
    return net.minecraft.world.level.block.state.properties.BlockStateProperties.ORIENTATION;
  }

  // ---- clicks ----

  static ItemStack value(int profile) {
    return switch (profile) {
      case 0 -> ItemStack.EMPTY;
      case 1 -> item("oak_planks", 17);
      case 2 -> item("stick", 64);
      case 3 -> item("diamond_sword", 1);
      default -> item("oak_planks", 63);
    };
  }

  static JsonElement encoded(ItemStack value) {
    if (value.isEmpty()) return JsonNull.INSTANCE;
    var row = new JsonArray(); row.add(BuiltInRegistries.ITEM.getId(value.getItem())); row.add(value.getCount()); row.add(value.getMaxStackSize());
    return row;
  }

  static JsonArray grid(CrafterBlockEntity crafter) { var row = new JsonArray(); for (int i = 0; i < 9; i++) row.add(encoded(crafter.getItem(i))); return row; }

  static JsonArray physical(Inventory inventory) {
    var result = new JsonArray();
    for (int slot = 0; slot < 46; slot++) {
      int index = slot >= 36 && slot <= 44 ? slot - 36 : slot >= 9 && slot <= 35 ? slot : slot == 45 ? 40 : slot >= 5 && slot <= 8 ? 44 - slot : -1;
      result.add(index < 0 ? JsonNull.INSTANCE : encoded(inventory.getItem(index)));
    }
    return result;
  }

  static void observe(JsonArray cases, boolean creative, int layout, int profile, int cursor, int slot, int action, int button) throws Exception {
    var world = (PlayerCraftingOracle.MenuWorld) unsafe.allocateInstance(PlayerCraftingOracle.MenuWorld.class); world.recipes = CampfireOracle.manager;
    var owner = (PlayerCraftingOracle.MenuPlayer) unsafe.allocateInstance(PlayerCraftingOracle.MenuPlayer.class); owner.world = world; owner.dropped = new ArrayList<>();
    var abilities = new Abilities(); abilities.instabuild = creative;
    var field = Player.class.getDeclaredField("abilities"); field.setAccessible(true); field.set(owner, abilities);
    var inventory = new Inventory(owner, new EntityEquipment());
    field = Player.class.getDeclaredField("inventory"); field.setAccessible(true); field.set(owner, inventory);
    var crafter = new CrafterBlockEntity(BlockPos.ZERO, Blocks.CRAFTER.defaultBlockState());
    // Layout 0: slots 1 and 4 disabled; layout 1: also planks in 0, 2 and 33.
    crafter.setSlotState(1, false); crafter.setSlotState(4, false);
    if (layout == 1) { crafter.setItem(0, value(1)); crafter.setItem(2, value(2)); inventory.setItem(33, value(1)); }
    var create = CrafterBlockEntity.class.getDeclaredMethod("createMenu", int.class, Inventory.class); create.setAccessible(true);
    var menu = (CrafterMenu) create.invoke(crafter, 17, inventory);
    // A disabled slot holds nothing (`setItem` would enable it).
    if (slot < 9 && crafter.isSlotDisabled(slot)) { if (profile != 0) return; }
    else menu.getSlot(slot).set(value(profile));
    menu.setCarried(value(cursor));
    var disabled = new JsonArray(); for (int i = 0; i < 9; i++) if (crafter.isSlotDisabled(i)) disabled.add(i);
    var before = grid(crafter); var player = physical(inventory); var carried = encoded(menu.getCarried());
    menu.clicked(slot, button, ContainerInput.values()[action], owner);
    var after = new JsonArray(); for (int i = 0; i < 9; i++) if (crafter.isSlotDisabled(i)) after.add(i);
    var row = new JsonObject();
    row.addProperty("creative", creative); row.addProperty("slot", slot); row.addProperty("action", action); row.addProperty("button", button);
    row.add("disabled", disabled); row.add("disabled_after", after);
    row.add("before", before); row.add("player", player); row.add("cursor", carried);
    row.add("after", grid(crafter)); row.add("player_after", physical(inventory)); row.add("cursor_after", encoded(menu.getCarried()));
    var drops = new JsonArray(); for (var drop : owner.dropped) drops.add(encoded(drop)); row.add("drops", drops);
    cases.add(row);
  }

  static JsonObject clicks() throws Exception {
    var u = sun.misc.Unsafe.class.getDeclaredField("theUnsafe"); u.setAccessible(true); unsafe = (sun.misc.Unsafe) u.get(null);
    var cases = new JsonArray();
    for (boolean creative : new boolean[]{false, true})
      for (int layout = 0; layout < 2; layout++)
        for (int slot : new int[]{0, 1, 2, 4, 8, 9, 33, 40})
          for (int profile = 0; profile < 5; profile++) {
            for (int cursor : new int[]{0, 1, 2, 4}) for (int button : new int[]{0, 1}) observe(cases, creative, layout, profile, cursor, slot, ContainerInput.PICKUP.ordinal(), button);
            observe(cases, creative, layout, profile, 0, slot, ContainerInput.QUICK_MOVE.ordinal(), 0);
            for (int button : new int[]{0, 8, 40}) observe(cases, creative, layout, profile, 0, slot, ContainerInput.SWAP.ordinal(), button);
          }
    var out = new JsonObject();
    out.addProperty("version", Pin.VERSION); out.addProperty("protocol", Pin.PROTOCOL);
    out.addProperty("menu_type", BuiltInRegistries.MENU.getId(MenuType.CRAFTER_3x3));
    out.add("cases", cases);
    return out;
  }

  public static void main(String[] args) throws Exception {
    CampfireOracle.load();
    switch (args[0]) {
      case "craft" -> {
        var cases = crafts();
        Files.writeString(Path.of(args[1]), new GsonBuilder().serializeNulls().create().toJson(cases));
        System.out.println("PASS: " + cases.size() + " vanilla crafter scripts through dispenseFrom, setSlotState, hopper inserts and serverTick.");
      }
      case "clicks" -> {
        var out = clicks();
        Files.writeString(Path.of(args[1]), new GsonBuilder().serializeNulls().create().toJson(out));
        System.out.println("PASS: " + out.getAsJsonArray("cases").size() + " actual crafter menu clicks.");
      }
      default -> throw new IllegalArgumentException("usage: CrafterOracle craft|clicks OUT.json");
    }
  }
}
