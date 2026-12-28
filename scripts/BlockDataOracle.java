import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.*;
import net.minecraft.core.component.*;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.nbt.*;
import net.minecraft.server.network.ServerGamePacketListenerImpl;
import net.minecraft.server.level.ServerLevel;
import net.minecraft.world.entity.player.Player;
import net.minecraft.world.item.*;
import net.minecraft.world.item.component.BlockItemStateProperties;
import net.minecraft.world.level.Level;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.entity.*;
import net.minecraft.world.level.block.state.BlockState;

/**
 * What a block gives as an item and an item as a block (VMC-005d), from the pinned version.
 *
 * - `facts OUT`: every state's `getCloneItemStack` with the block entity it creates:
 *   runs `[first, last, item or null, block_state component or null]`. A decorated
 *   pot's sides come from its block entity and are left out.
 * - `cases OUT`: items with components and block entity data, placed through
 *   `BlockItem`'s own steps after the block is set (`updateBlockStateFromTag`,
 *   `updateCustomBlockEntityTag`, `applyComponentsFromItemStack`): the state and the
 *   compound saved, the components its block loot copies (`collectComponents`), and
 *   the items picked without and with its data. Compounds are network NBT in hex.
 */
public class BlockDataOracle {
  static final BlockPos POS = SignOracle.POS;
  static RegistryAccess access;
  static Random random = new Random(5005L);

  public static void main(String[] args) throws Exception {
    var lookup = MiningToolOracle.initialize();
    access = NetworkRegistries.load(lookup);
    var f = sun.misc.Unsafe.class.getDeclaredField("theUnsafe");
    f.setAccessible(true);
    SignOracle.unsafe = (sun.misc.Unsafe) f.get(null);
    SignOracle.access = access;
    var out = args[0].equals("facts") ? facts() : cases();
    out.addProperty("version", Pin.VERSION);
    Files.writeString(Path.of(args[1]), new GsonBuilder().serializeNulls().create().toJson(out) + "\n");
  }

  static SignOracle.World world(BlockState state, boolean leveled) throws Exception {
    var world = SignOracle.world(state);
    if (state.getBlock() instanceof EntityBlock block) {
      world.entity = block.newBlockEntity(POS, state);
      if (world.entity != null && leveled) world.entity.setLevel(world);
    }
    return world;
  }

  static JsonObject facts() throws Exception {
    var runs = new JsonArray();
    JsonArray last = null;
    int count = 0;
    for (BlockState state : Block.BLOCK_STATE_REGISTRY) {
      int id = Block.getId(state);
      if (id != count++) throw new IllegalStateException("state order");
      var stack = state.getCloneItemStack(world(state, false), POS, false);
      JsonElement item = stack.isEmpty() ? JsonNull.INSTANCE : new JsonPrimitive(BuiltInRegistries.ITEM.getId(stack.getItem()));
      JsonElement properties = JsonNull.INSTANCE;
      if (!stack.isEmpty()) {
        var held = stack.get(DataComponents.BLOCK_STATE);
        if (held != null && !held.isEmpty()) {
          var map = new JsonObject();
          new TreeMap<>(held.properties()).forEach(map::addProperty);
          properties = map;
        }
        var rest = stack.copy();
        rest.remove(DataComponents.BLOCK_STATE);
        if (stack.getCount() != 1 || !rest.getComponentsPatch().forget(t -> t == DataComponents.BLOCK_STATE || t == DataComponents.POT_DECORATIONS).isEmpty())
          throw new IllegalStateException("clone of " + state + ": " + stack.getComponentsPatch());
      }
      if (last != null && last.get(2).equals(item) && last.get(3).equals(properties)) {
        last.set(1, new JsonPrimitive(id));
      } else {
        last = new JsonArray();
        last.add(id);
        last.add(id);
        last.add(item);
        last.add(properties);
        runs.add(last);
      }
    }
    var out = new JsonObject();
    out.addProperty("state_count", count);
    out.add("runs", runs);
    return out;
  }

  static <T> T pick(List<T> list) { return list.get(random.nextInt(list.size())); }
  static boolean chance(int n) { return random.nextInt(n) == 0; }

  static final List<String> HELD = List.of(
      "{id:'minecraft:stone',count:3}", "{id:'minecraft:diamond_sword',components:{'minecraft:damage':5}}",
      "{id:'minecraft:oak_log',count:64}", "{id:'minecraft:apple',components:{'minecraft:custom_name':'Core'}}");
  static final List<String> SHERDS = List.of("minecraft:angler_pottery_sherd", "minecraft:brick", "minecraft:skull_pottery_sherd");

  // `minecraft:container`: slots `slot` with a held item.
  static String container(int size, int most) {
    var slots = new ArrayList<Integer>();
    for (int i = 0; i < size; i++) slots.add(i);
    Collections.shuffle(slots, random);
    var parts = new ArrayList<String>();
    for (int i = 0; i < 1 + random.nextInt(most); i++) parts.add("{slot:" + slots.get(i) + ",item:" + pick(HELD) + "}");
    return "'minecraft:container':[" + String.join(",", parts) + "]";
  }

  static String items(int size) {
    return "Items:[{Slot:" + random.nextInt(size) + "b,id:'minecraft:dirt',count:" + (1 + random.nextInt(64)) + "}]";
  }

  static int size(BlockEntity entity) { return entity instanceof net.minecraft.world.Container held ? held.getContainerSize() : 0; }

  static JsonObject cases() throws Exception {
    var custom = BlockItem.class.getDeclaredMethod("updateCustomBlockEntityTag", Level.class, Player.class, BlockPos.class, ItemStack.class);
    var add = ServerGamePacketListenerImpl.class.getDeclaredMethod("addBlockDataToItem", BlockState.class, ServerLevel.class, BlockPos.class, ItemStack.class);
    add.setAccessible(true);
    var ops = access.createSerializationContext(NbtOps.INSTANCE);
    var pool = new ArrayList<Item>(List.of(Items.CHEST, Items.TRAPPED_CHEST, Items.BARREL, Items.HOPPER, Items.DROPPER,
      Items.DISPENSER, Items.FURNACE, Items.SMOKER, Items.BLAST_FURNACE, Items.BREWING_STAND, Items.CRAFTER, Items.SHULKER_BOX));
    pool.addAll(List.of(Items.CAMPFIRE, Items.CHISELED_BOOKSHELF, Items.OAK_SHELF, Items.DECORATED_POT, Items.DECORATED_POT,
        Items.JUKEBOX, Items.LECTERN, Items.PLAYER_HEAD, Items.PLAYER_HEAD, Items.CREEPER_HEAD, Items.ENCHANTING_TABLE, Items.OAK_SIGN));
    for (var item : List.of(Items.BANNER.pick(DyeColor.WHITE), Items.BANNER.pick(DyeColor.RED))) { pool.add(item); pool.add(item); }
    var rows = new JsonArray();
    for (int i = 0; i < 4000; i++) {
      var item = pick(pool);
      var state = ((BlockItem) item).getBlock().defaultBlockState();
      var world = world(state, true);
      var entity = world.entity;
      var type = BuiltInRegistries.BLOCK_ENTITY_TYPE.getKey(entity.getType()).toString();
      int size = size(entity);
      var parts = new ArrayList<String>();
      // A container holding both contents and a loot table saves only the table.
      boolean loot = entity instanceof RandomizableContainerBlockEntity && chance(10);
      if (chance(3)) parts.add("'minecraft:custom_name':" + pick(List.of("'Named'", "{text:'Red',color:'red'}")));
      if (chance(8)) parts.add("'minecraft:rarity':'rare'");
      if (item == Items.DECORATED_POT) {
        if (!chance(3)) parts.add("'minecraft:pot_decorations':{" + (chance(3) ? "" : "back:'" + pick(SHERDS) + "',")
            + (chance(3) ? "" : "left:'" + pick(SHERDS) + "',") + "front:'" + pick(SHERDS) + "'}");
        if (!chance(3)) parts.add("'minecraft:container':[{slot:0,item:" + pick(HELD) + "}]");
      } else if (size > 0 && !loot && !chance(3)) parts.add(container(size, Math.min(size, 4)));
      if (size > 4 && item != Items.PLAYER_HEAD && chance(12)) parts.add("'minecraft:lock':{items:'minecraft:stick'}");
      if (loot)
        parts.add("'minecraft:container_loot':{loot_table:'minecraft:chests/simple_dungeon',seed:77L}");
      if (entity instanceof BannerBlockEntity && !chance(4))
        parts.add("'minecraft:banner_patterns':[{pattern:'minecraft:creeper',color:'black'}" + (chance(2) ? ",{pattern:'minecraft:border',color:'lime'}" : "") + "]");
      if (item == Items.PLAYER_HEAD) {
        if (!chance(3)) parts.add("'minecraft:profile':" + pick(List.of("{name:'Someone'}",
            "{name:'Skin',id:[I;1,2,3,4],properties:[{name:'textures',value:'e30='}]}")));
        if (chance(3)) parts.add("'minecraft:note_block_sound':'minecraft:entity.pig.ambient'");
      }
      if (chance(4)) {
        var data = new ArrayList<String>();
        data.add("id:'" + (chance(6) ? "minecraft:bell" : type) + "'");
        if (size > 0 && !loot && item != Items.DECORATED_POT && item != Items.LECTERN && item != Items.JUKEBOX) data.add(items(size));
        if (item == Items.DECORATED_POT) data.add("item:{id:'minecraft:dirt',count:4}");
        if (item == Items.JUKEBOX) data.add("RecordItem:{id:'minecraft:music_disc_cat',count:1}");
        if (item == Items.LECTERN) data.add("Book:{id:'minecraft:writable_book',count:1},Page:0");
        if (item == Items.CHISELED_BOOKSHELF) data.add("last_interacted_slot:3");
        if (item == Items.OAK_SHELF) data.add("align_items_to_bottom:1b");
        if (item == Items.HOPPER) data.add("TransferCooldown:5");
        if (item == Items.FURNACE) data.add("lit_time_remaining:20s,lit_total_time:200s");
        parts.add("'minecraft:block_entity_data':{" + String.join(",", data) + "}");
      }
      if (chance(6)) parts.add("'minecraft:block_state':{" + pick(List.of("facing:'east'", "facing:'nowhere'", "rotation:'7'", "lit:'false'", "honey:'2'")) + "}");
      var tag = SignOracle.snbt("{id:'" + BuiltInRegistries.ITEM.getKey(item) + "',count:1,components:{" + String.join(",", parts) + "}}");
      var stack = ItemStack.CODEC.parse(ops, tag).getOrThrow();
      var user = SignOracle.user(world, true, true);
      user.operator = !chance(3);
      state = stack.getOrDefault(DataComponents.BLOCK_STATE, BlockItemStateProperties.EMPTY).apply(state);
      world.state = state;
      entity.setBlockState(state);
      custom.invoke(null, world, user, POS, stack);
      entity.applyComponentsFromItemStack(stack);
      var row = new JsonObject();
      row.addProperty("item", SignOracle.hex(tag));
      row.addProperty("snbt", tag.toString());
      row.addProperty("operator", user.operator);
      row.addProperty("state", Block.getId(state));
      row.addProperty("saved", SignOracle.saved(entity));
      row.addProperty("components", SignOracle.hex(DataComponentMap.CODEC.encodeStart(ops, entity.collectComponents()).getOrThrow()));
      var plain = state.getCloneItemStack(world, POS, false);
      row.addProperty("picked", SignOracle.hex(ItemStack.CODEC.encodeStart(ops, plain).getOrThrow()));
      var full = state.getCloneItemStack(world, POS, true);
      add.invoke(null, state, world, POS, full);
      row.addProperty("full", SignOracle.hex(ItemStack.CODEC.encodeStart(ops, full).getOrThrow()));
      rows.add(row);
    }
    var out = new JsonObject();
    out.add("cases", rows);
    return out;
  }
}
