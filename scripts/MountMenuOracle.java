import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.registries.Registries;
import net.minecraft.world.entity.EquipmentSlot;
import net.minecraft.world.entity.player.*;
import net.minecraft.world.entity.animal.equine.*;
import net.minecraft.world.inventory.*;
import net.minecraft.world.item.ItemStack;
import net.minecraft.world.level.GameType;

/** Clicks in the menu of a horse or a llama (`HorseInventoryMenu`, VMC-046c3): slots, limits, quick moves and what the animal sounds of. */
public class MountMenuOracle {
  static AnimalOracle.Farm level;

  static class Clicker extends MobAiOracle.Fighter {
    int dropped;
    Clicker(GameType mode) { super(level, 1, mode); }
    public net.minecraft.world.entity.item.ItemEntity drop(ItemStack stack, boolean random, net.minecraft.util.Prediction prediction) { dropped++; return null; }
  }

  /** What lies in a slot; a leading `!` binds it by a curse. */
  static ItemStack stack(String what) {
    if (what == null) return ItemStack.EMPTY;
    boolean bound = what.startsWith("!");
    var parts = (bound ? what.substring(1) : what).split("\\*");
    var stack = EquineOracle.stack(parts[0], parts.length > 1 ? Integer.parseInt(parts[1]) : 1);
    if (bound) stack.enchant(level.registryAccess().lookupOrThrow(Registries.ENCHANTMENT).getOrThrow(net.minecraft.world.item.enchantment.Enchantments.BINDING_CURSE), 1);
    return stack;
  }

  static JsonElement shown(ItemStack stack) {
    var row = AnimalOracle.held(stack);
    if (row.isJsonArray()) row.getAsJsonArray().add(stack.isEnchanted());
    return row;
  }

  static JsonArray player(Inventory inventory) {
    var result = new JsonArray();
    for (int slot = 0; slot < 46; slot++) {
      int index = slot >= 36 && slot <= 44 ? slot - 36 : slot >= 9 && slot <= 35 ? slot : slot == 45 ? 40 : slot >= 5 && slot <= 8 ? 44 - slot : -1;
      result.add(index < 0 ? JsonNull.INSTANCE : shown(inventory.getItem(index)));
    }
    return result;
  }

  static JsonArray mount(AbstractHorse horse) throws Exception {
    var result = new JsonArray(); var inventory = EquineOracle.inventory(horse);
    result.add(shown(horse.getItemBySlot(EquipmentSlot.SADDLE))); result.add(shown(horse.getItemBySlot(EquipmentSlot.BODY)));
    for (int i = 0; i < inventory.getContainerSize(); i++) result.add(shown(inventory.getItem(i)));
    return result;
  }

  static JsonObject click(String type, int strength, boolean chest, boolean creative, String worn, int layout, int slot, String in, String cursor,
      ContainerInput action, int button) throws Exception {
    level.sounds.clear(); level.entities.clear();
    var horse = (AbstractHorse)MobAiOracle.mob("minecraft:" + type, level);
    level.entities.add(horse);
    var data = new HashMap<String, Object>(Map.of("tame", true));
    if (strength > 0) data.put("strength", strength);
    if (horse instanceof AbstractChestedHorse) data.put("chest", chest);
    EquineOracle.setup(horse, data);
    var owner = new Clicker(creative ? GameType.CREATIVE : GameType.SURVIVAL); owner.getAbilities().instabuild = creative;
    var menu = new HorseInventoryMenu(17, owner.getInventory(), EquineOracle.inventory(horse), horse, horse.getInventoryColumns());
    int size = menu.slots.size() - 36;
    // Around the click: nothing, all full, or room for some.
    for (int i = 2; i < menu.slots.size(); i++) {
      if (layout == 1 || layout == 2 && i % 5 != 0) menu.getSlot(i).set(stack("bedrock*64"));
      else if (layout == 2 && i % 2 == 0) menu.getSlot(i).set(stack("white_carpet*60"));
    }
    horse.setItemSlot(EquipmentSlot.SADDLE, worn == null ? ItemStack.EMPTY : stack("saddle"));
    horse.setItemSlot(EquipmentSlot.BODY, stack(worn == null || worn.isEmpty() ? null : worn));
    owner.getInventory().setItem(40, stack("egg*5"));
    int at = slot < 0 ? menu.slots.size() + slot : slot;
    if (at >= 2) menu.getSlot(at).set(stack(in));
    else if (in != null) menu.getSlot(at).set(stack(in));
    menu.setCarried(stack(cursor));
    MobAiOracle.field(net.minecraft.world.entity.Entity.class, "firstTick").setBoolean(horse, false);
    horse.getRandom().setSeed(1L); level.sounds.clear();
    var row = new JsonObject();
    row.addProperty("type", "minecraft:" + type); row.addProperty("saddled", horse.canUseSlot(EquipmentSlot.SADDLE)); row.addProperty("columns", horse.getInventoryColumns());
    row.addProperty("creative", creative); row.addProperty("slot", at); row.addProperty("action", action.ordinal()); row.addProperty("button", button);
    row.add("before", mount(horse)); row.add("player", player(owner.getInventory())); row.add("cursor", shown(menu.getCarried()));
    menu.clicked(at, button, action, owner);
    if (owner.dropped != 0) throw new AssertionError("Unexpected native drop");
    row.add("after", mount(horse)); row.add("player_after", player(owner.getInventory())); row.add("cursor_after", shown(menu.getCarried()));
    var sounds = new JsonArray(); level.sounds.getOrDefault(horse, List.of()).forEach(s -> sounds.add(s.get("sound"))); row.add("sounds", sounds);
    return row;
  }

  public static void main(String[] args) throws Exception {
    level = AnimalOracle.farm(AnimalOracle.boot());
    level.edits = new ArrayList<>(); level.added = new ArrayList<>();
    var cases = new JsonArray();
    record Shape(String type, int strength, boolean chest) {}
    var shapes = List.of(new Shape("horse", 0, false), new Shape("skeleton_horse", 0, false), new Shape("zombie_horse", 0, false),
        new Shape("donkey", 0, false), new Shape("donkey", 0, true), new Shape("mule", 0, true), new Shape("llama", 3, false),
        new Shape("llama", 1, true), new Shape("llama", 5, true), new Shape("trader_llama", 3, true));
    var things = Arrays.asList(null, "saddle", "!saddle", "iron_horse_armor", "!leather_horse_armor", "white_carpet*17", "stone*64");
    // Of the plain clicks, which are all alike, some.
    var pick = new Random(46L);
    for (var shape : shapes) for (boolean creative : new boolean[] {false, true}) for (int layout = 0; layout < 3; layout++)
      for (var worn : Arrays.asList(null, "", shape.type.endsWith("llama") ? "red_carpet" : "diamond_horse_armor"))
        for (int slot : new int[] {0, 1, 2, -37, -36, -10, -9, -1}) {
          if (slot == -37 && !shape.chest) continue;
          for (var in : things) {
            // Its own two hold what they are made for.
            if (slot == 0 && !(in == null || in.endsWith("saddle"))) continue;
            if (slot == 1 && !(in == null || (shape.type.endsWith("llama") ? in.endsWith("carpet*17") : in.endsWith("armor")))) continue;
            var laid = slot == 1 && in != null && in.contains("carpet") ? "white_carpet" : in;
            for (var cursor : things) for (int button : new int[] {0, 1}) if (pick.nextInt(6) == 0)
              cases.add(click(shape.type, shape.strength, shape.chest, creative, worn, layout, slot, laid, cursor, ContainerInput.PICKUP, button));
            cases.add(click(shape.type, shape.strength, shape.chest, creative, worn, layout, slot, laid, null, ContainerInput.QUICK_MOVE, 0));
            for (int button : new int[] {0, 8, 40}) if (pick.nextInt(3) == 0)
              cases.add(click(shape.type, shape.strength, shape.chest, creative, worn, layout, slot, laid, null, ContainerInput.SWAP, button));
          }
        }
    var out = new JsonObject(); out.addProperty("version", "26.3"); out.addProperty("server_sha1", "33680f5f2ac32864d6d7cf5e56a705fdb3e05f4c"); out.add("cases", cases);
    Files.writeString(Path.of(args[0]), new Gson().toJson(out));
    System.out.println("PASS: " + cases.size() + " clicks in the menus of horses and llamas.");
  }
}
