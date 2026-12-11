import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.*;
import net.minecraft.core.component.DataComponents;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.server.level.ServerLevel;
import net.minecraft.server.level.ServerPlayer;
import net.minecraft.sounds.SoundEvent;
import net.minecraft.sounds.SoundSource;
import net.minecraft.world.InteractionHand;
import net.minecraft.world.InteractionResult;
import net.minecraft.world.entity.Entity;
import net.minecraft.world.entity.EntityEquipment;
import net.minecraft.world.entity.player.Abilities;
import net.minecraft.world.entity.player.Inventory;
import net.minecraft.world.entity.player.Player;
import net.minecraft.world.item.*;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.entity.*;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.block.state.properties.SideChainPart;
import net.minecraft.world.level.gameevent.GameEvent;
import net.minecraft.world.phys.BlockHitResult;
import net.minecraft.world.phys.Vec3;

/**
 * Chiseled bookshelves and shelves (VMC-032c6b), from pinned 26.3. `cases OUT`:
 *
 * - `hits`: `SelectableSlotContainer.getHitSlot` of both blocks over random
 *   faces, facings and click positions (as the network gives them: the block
 *   position plus float offsets), boundaries included.
 * - `bookshelves`: a real `ChiseledBookShelfBlock`'s `useItemOn` then, for a
 *   main-hand `TRY_WITH_EMPTY_HAND`, `useWithoutItem`, over random contents,
 *   held stacks and clicks: the outcome, slots, state, last slot, the hand,
 *   the book given to the player and the sounds.
 * - `shelves`: an unpowered `ShelfBlock`'s use: the outcome, slots, the
 *   selected hotbar stack and the sounds.
 * - `chains`: a powered chain of one to three shelves and the hotbar swap.
 * - `signals`: a shelf's comparator output from each side, and a chiseled
 *   bookshelf's from its last slot.
 */
public class ShelfOracle {
  static final BlockPos POS = new BlockPos(3, 64, -5);

  /** A level of a few blocks and their entities; records what they send. */
  static class World extends ServerLevel {
    Map<BlockPos,BlockState> states; Map<BlockPos,BlockEntity> entities; RegistryAccess access;
    List<JsonArray> events;
    private World(){super(null,null,null,null,null,null,false,0L,List.of(),false);}
    public BlockState getBlockState(BlockPos pos){return states.getOrDefault(pos,Blocks.AIR.defaultBlockState());}
    public BlockEntity getBlockEntity(BlockPos pos){return entities.get(pos);}
    public boolean isClientSide(){return false;}
    public RegistryAccess registryAccess(){return access;}
    public boolean setBlock(BlockPos pos,BlockState s,int flags,int limit){
      states.put(pos.immutable(),s);var entity=entities.get(pos);if(entity!=null)entity.setBlockState(s);return true;
    }
    public void playSound(Entity except,BlockPos pos,SoundEvent sound,SoundSource source,float volume,float pitch){
      var row=new JsonArray();row.add("sound");row.add(sound.location().toString());
      row.add(pos.getX()-POS.getX());row.add(pos.getY()-POS.getY());row.add(pos.getZ()-POS.getZ());row.add(volume);row.add(pitch);
      events.add(row);
    }
    public void gameEvent(Holder<GameEvent> event,Vec3 at,GameEvent.Context context){}
    public void gameEvent(Entity entity,Holder<GameEvent> event,BlockPos pos){}
    public void sendBlockUpdated(BlockPos pos,BlockState old,BlockState current,int flags){}
    public void updateNeighborsAt(BlockPos pos,Block block){}
    public void blockEntityChanged(BlockPos pos){}
    public void updateNeighbourForOutputSignal(BlockPos pos,Block block){}
  }

  /** The inventory a bookshelf's book goes to: it records the stack and takes it. */
  static class Given extends Inventory {
    ItemStack got;
    private Given(){super(null,null);}
    public boolean add(ItemStack stack){got=stack.copy();stack.setCount(0);return true;}
  }

  /** A player who uses blocks: its abilities, its hand and an inventory. */
  static class User extends ServerPlayer {
    ItemStack held=ItemStack.EMPTY; Inventory items;
    private User(){super(null,null,null,null);}
    public ItemStack getItemInHand(InteractionHand hand){return held;}
    public Inventory getInventory(){return items;}
    public void awardStat(net.minecraft.stats.Stat<?> stat,int count){}
    public void awardStat(net.minecraft.stats.Stat<?> stat){}
  }

  static sun.misc.Unsafe unsafe;
  static RegistryAccess access;

  public static void main(String[] args)throws Exception {
    var lookup=MiningToolOracle.initialize();
    access=NetworkRegistries.load(lookup);
    var f=sun.misc.Unsafe.class.getDeclaredField("theUnsafe");f.setAccessible(true);unsafe=(sun.misc.Unsafe)f.get(null);
    var out=new JsonObject();out.addProperty("version","26.3");out.addProperty("data_version",5023);
    out.addProperty("server_sha1","33680f5f2ac32864d6d7cf5e56a705fdb3e05f4c");
    cases(out);
    Files.writeString(Path.of(args[1]),new GsonBuilder().setPrettyPrinting().create().toJson(out)+"\n");
  }

  static World world()throws Exception{
    var world=(World)unsafe.allocateInstance(World.class);
    world.states=new HashMap<>();world.entities=new HashMap<>();world.access=access;world.events=new ArrayList<>();
    return world;
  }

  static void put(World world,BlockPos pos,BlockState state,BlockEntity entity){
    world.states.put(pos,state);world.entities.put(pos,entity);entity.setLevel(world);
  }

  static User user(boolean creative,Inventory items)throws Exception{
    var user=(User)unsafe.allocateInstance(User.class);
    var abilities=new Abilities();abilities.instabuild=creative;
    var field=Player.class.getDeclaredField("abilities");field.setAccessible(true);field.set(user,abilities);
    user.items=items;
    return user;
  }

  /** A real inventory for `user`, with its selected slot. */
  static Inventory inventory(User user,int selected)throws Exception{
    var inventory=new Inventory(user,new EntityEquipment());user.items=inventory;inventory.setSelectedSlot(selected);return inventory;
  }

  static JsonElement stack(ItemStack stack){
    if(stack==null||stack.isEmpty())return JsonNull.INSTANCE;
    var row=new JsonArray();row.add(BuiltInRegistries.ITEM.getKey(stack.getItem()).toString());row.add(stack.getCount());
    Integer cost=stack.getComponentsPatch().isEmpty()?null:stack.get(DataComponents.REPAIR_COST);
    row.add(cost==null?0:cost);
    return row;
  }

  static ItemStack make(Item item,int count,int cost){
    var stack=new ItemStack(item,count);if(cost!=0)stack.set(DataComponents.REPAIR_COST,cost);return stack;
  }

  static String outcome(InteractionResult result){
    if(result instanceof InteractionResult.TryEmptyHandInteraction)return "try_empty";
    if(result instanceof InteractionResult.Success success)
      return success.swingSource()==InteractionResult.SwingSource.SERVER_ONLY?"success_server":success.swingSource()==InteractionResult.SwingSource.NONE?"consume":"success";
    return "pass";
  }

  /** `useItemOn`, then `useWithoutItem` for the main hand's `TRY_WITH_EMPTY_HAND`. */
  static String use(World world,BlockPos pos,User user,ItemStack held,InteractionHand hand,BlockHitResult hit){
    user.held=held;
    var state=world.getBlockState(pos);
    var first=state.useItemOn(held,world,user,hand,hit);
    if(first instanceof InteractionResult.TryEmptyHandInteraction&&hand==InteractionHand.MAIN_HAND)
      return "without_item:"+outcome(state.useWithoutItem(world,user,hit));
    return "item:"+outcome(first);
  }

  static final float[] EDGES={0f,1f/3f,0.33333334f,2f/3f,0.6666667f,0.5f,0.49999997f,0.5000001f,1f,0.0625f,0.9999999f};

  static float coordinate(Random random){return random.nextInt(4)==0?EDGES[random.nextInt(EDGES.length)]:random.nextFloat();}

  /** A click on `face` of the block at `pos` at the float offsets, as the network carries it. */
  static BlockHitResult hit(BlockPos pos,Direction face,float x,float y,float z){
    return new BlockHitResult(new Vec3(pos.getX()+(double)x,pos.getY()+(double)y,pos.getZ()+(double)z),face,pos,false);
  }

  static JsonArray cursor(float x,float y,float z){var row=new JsonArray();row.add(x);row.add(y);row.add(z);return row;}

  static JsonArray slots(NonNullList<ItemStack> items){var row=new JsonArray();for(var s:items)row.add(stack(s));return row;}

  static JsonArray events(World world){var events=new JsonArray();world.events.forEach(events::add);return events;}

  static final List<Direction> HORIZONTAL=List.of(Direction.NORTH,Direction.SOUTH,Direction.WEST,Direction.EAST);

  static void cases(JsonObject out)throws Exception{
    var random=new Random(3262L);
    var bookshelf=(SelectableSlotContainer)Blocks.CHISELED_BOOKSHELF;var shelf=(SelectableSlotContainer)Blocks.OAK_SHELF;

    var hits=new JsonArray();
    for(int i=0;i<4000;i++){
      var facing=HORIZONTAL.get(random.nextInt(4));
      var face=random.nextInt(3)==0?Direction.values()[random.nextInt(6)]:facing;
      float x=coordinate(random),y=coordinate(random),z=coordinate(random);
      var h=hit(POS,face,x,y,z);
      var row=new JsonObject();row.addProperty("facing",facing.getSerializedName());row.addProperty("face",face.ordinal());
      row.add("cursor",cursor(x,y,z));
      var a=bookshelf.getHitSlot(h,facing);var b=shelf.getHitSlot(h,facing);
      row.add("bookshelf",a.isPresent()?new JsonPrimitive(a.getAsInt()):JsonNull.INSTANCE);
      row.add("shelf",b.isPresent()?new JsonPrimitive(b.getAsInt()):JsonNull.INSTANCE);
      hits.add(row);
    }
    out.add("hits",hits);

    var books=new Item[]{Items.BOOK,Items.ENCHANTED_BOOK,Items.WRITABLE_BOOK,Items.WRITTEN_BOOK,Items.KNOWLEDGE_BOOK};
    var others=new Item[]{Items.STONE,Items.DIAMOND_SWORD,Items.ENDER_PEARL,Items.PAPER};

    var bookshelves=new JsonArray();
    for(int i=0;i<1500;i++){
      var facing=HORIZONTAL.get(random.nextInt(4));
      var state=Blocks.CHISELED_BOOKSHELF.defaultBlockState().setValue(ChiseledBookShelfBlock.FACING,facing);
      var entity=new ChiseledBookShelfBlockEntity(POS,state);
      var contents=new JsonArray();
      for(int slot=0;slot<6;slot++){
        ItemStack book=random.nextInt(5)<2?make(books[random.nextInt(books.length)],1,random.nextInt(6)==0?2:0):ItemStack.EMPTY;
        entity.getItems().set(slot,book);contents.add(stack(book));
        state=state.setValue(ChiseledBookShelfBlock.SLOT_OCCUPIED_PROPERTIES.get(slot),!book.isEmpty());
      }
      entity.setBlockState(state);
      int last=random.nextInt(7)-1;
      var lastField=ChiseledBookShelfBlockEntity.class.getDeclaredField("lastInteractedSlot");lastField.setAccessible(true);lastField.set(entity,last);
      var world=world();put(world,POS,state,entity);
      ItemStack held=switch(random.nextInt(4)){
        case 0->ItemStack.EMPTY;
        case 1->make(others[random.nextInt(others.length)],1+random.nextInt(16),0);
        default->{var item=books[random.nextInt(books.length)];yield make(item,1+random.nextInt(item.getDefaultMaxStackSize()),random.nextInt(6)==0?2:0);}
      };
      boolean creative=random.nextInt(4)==0;
      var hand=random.nextInt(5)==0?InteractionHand.OFF_HAND:InteractionHand.MAIN_HAND;
      var face=random.nextInt(5)==0?Direction.values()[random.nextInt(6)]:facing;
      float x=coordinate(random),y=coordinate(random),z=coordinate(random);
      var given=(Given)unsafe.allocateInstance(Given.class);
      var row=new JsonObject();
      row.addProperty("state",Block.getId(state));row.add("slots",contents);row.addProperty("last",last);
      row.add("held",stack(held));row.addProperty("creative",creative);
      row.addProperty("hand",hand==InteractionHand.MAIN_HAND?"main":"off");
      row.addProperty("face",face.ordinal());row.add("cursor",cursor(x,y,z));
      var heldCopy=held.copy();
      row.addProperty("result",use(world,POS,user(creative,given),heldCopy,hand,hit(POS,face,x,y,z)));
      row.add("slots_after",slots(entity.getItems()));row.addProperty("state_after",Block.getId(world.getBlockState(POS)));
      row.addProperty("last_after",entity.getLastInteractedSlot());
      row.add("held_after",stack(heldCopy));row.add("given",stack(given.got));row.add("events",events(world));
      bookshelves.add(row);
    }
    out.add("bookshelves",bookshelves);

    var shelves=new JsonArray();
    for(int i=0;i<1500;i++){
      var facing=HORIZONTAL.get(random.nextInt(4));
      var state=Blocks.OAK_SHELF.defaultBlockState().setValue(ShelfBlock.FACING,facing);
      var entity=new ShelfBlockEntity(POS,state);
      var contents=new JsonArray();
      for(int slot=0;slot<3;slot++){
        ItemStack item=random.nextBoolean()?ItemStack.EMPTY:randomStack(random,books,others);
        entity.getItems().set(slot,item);contents.add(stack(item));
      }
      var world=world();put(world,POS,state,entity);
      ItemStack held=random.nextInt(3)==0?ItemStack.EMPTY:randomStack(random,books,others);
      boolean creative=random.nextInt(4)==0;
      var hand=random.nextInt(6)==0?InteractionHand.OFF_HAND:InteractionHand.MAIN_HAND;
      var face=random.nextInt(6)==0?Direction.values()[random.nextInt(6)]:facing;
      float x=coordinate(random),y=coordinate(random),z=coordinate(random);
      var user=user(creative,null);int selected=random.nextInt(9);var inventory=inventory(user,selected);
      var heldCopy=held.copy();
      if(hand==InteractionHand.MAIN_HAND)inventory.setItem(selected,heldCopy);
      var row=new JsonObject();
      row.addProperty("state",Block.getId(state));row.add("slots",contents);row.add("held",stack(held));
      row.addProperty("creative",creative);row.addProperty("hand",hand==InteractionHand.MAIN_HAND?"main":"off");
      row.addProperty("face",face.ordinal());row.add("cursor",cursor(x,y,z));
      row.addProperty("result",use(world,POS,user,heldCopy,hand,hit(POS,face,x,y,z)));
      row.add("slots_after",slots(entity.getItems()));
      row.add("selected_after",stack(inventory.getItem(selected)));row.add("events",events(world));
      shelves.add(row);
    }
    out.add("shelves",shelves);

    var chains=new JsonArray();
    var parts=Map.of(1,List.of(SideChainPart.UNCONNECTED),2,List.of(SideChainPart.LEFT,SideChainPart.RIGHT),
      3,List.of(SideChainPart.LEFT,SideChainPart.CENTER,SideChainPart.RIGHT));
    for(int i=0;i<400;i++){
      var facing=HORIZONTAL.get(random.nextInt(4));var left=facing.getClockWise();var right=facing.getCounterClockWise();
      int count=1+random.nextInt(3);int clicked=random.nextInt(count);
      var world=world();var entities=new ArrayList<ShelfBlockEntity>();var layout=new JsonArray();
      for(int index=0;index<count;index++){
        var pos=POS.relative(right,index-clicked);
        var state=Blocks.OAK_SHELF.defaultBlockState().setValue(ShelfBlock.FACING,facing).setValue(ShelfBlock.POWERED,true)
          .setValue(ShelfBlock.SIDE_CHAIN_PART,parts.get(count).get(index));
        var entity=new ShelfBlockEntity(pos,state);var contents=new JsonArray();
        for(int slot=0;slot<3;slot++){
          ItemStack item=random.nextBoolean()?ItemStack.EMPTY:randomStack(random,books,others);
          entity.getItems().set(slot,item);contents.add(stack(item));
        }
        put(world,pos,state,entity);entities.add(entity);
        var cell=new JsonObject();cell.addProperty("offset",index-clicked);cell.addProperty("state",Block.getId(state));cell.add("slots",contents);
        layout.add(cell);
      }
      var user=user(random.nextInt(4)==0,null);int selected=random.nextInt(9);var inventory=inventory(user,selected);
      var hotbar=new JsonArray();
      for(int slot=0;slot<9;slot++){
        ItemStack item=random.nextBoolean()?ItemStack.EMPTY:randomStack(random,books,others);
        inventory.setItem(slot,item);hotbar.add(stack(item));
      }
      var face=facing;float x=coordinate(random),y=coordinate(random),z=coordinate(random);
      var row=new JsonObject();row.addProperty("facing",facing.getSerializedName());row.add("layout",layout);
      row.add("hotbar",hotbar);row.addProperty("selected",selected);row.add("cursor",cursor(x,y,z));
      row.addProperty("result",use(world,POS,user,inventory.getItem(selected),InteractionHand.MAIN_HAND,hit(POS,face,x,y,z)));
      var after=new JsonArray();for(var entity:entities)after.add(slots(entity.getItems()));row.add("layout_after",after);
      var hotbarAfter=new JsonArray();for(int slot=0;slot<9;slot++)hotbarAfter.add(stack(inventory.getItem(slot)));
      row.add("hotbar_after",hotbarAfter);row.add("events",events(world));
      chains.add(row);
    }
    out.add("chains",chains);

    var signals=new JsonArray();
    for(int i=0;i<300;i++){
      var facing=HORIZONTAL.get(random.nextInt(4));
      var state=Blocks.OAK_SHELF.defaultBlockState().setValue(ShelfBlock.FACING,facing);
      var entity=new ShelfBlockEntity(POS,state);var contents=new JsonArray();
      for(int slot=0;slot<3;slot++){
        ItemStack item=random.nextBoolean()?ItemStack.EMPTY:randomStack(random,books,others);
        entity.getItems().set(slot,item);contents.add(stack(item));
      }
      var world=world();put(world,POS,state,entity);
      var row=new JsonObject();row.addProperty("state",Block.getId(state));row.add("slots",contents);
      var bySide=new JsonObject();
      for(var side:HORIZONTAL)bySide.addProperty(side.getSerializedName(),state.getAnalogOutputSignal(world,POS,side));
      row.add("signals",bySide);
      int last=random.nextInt(7)-1;
      var bookState=Blocks.CHISELED_BOOKSHELF.defaultBlockState();var books2=new ChiseledBookShelfBlockEntity(POS,bookState);
      var lastField=ChiseledBookShelfBlockEntity.class.getDeclaredField("lastInteractedSlot");lastField.setAccessible(true);lastField.set(books2,last);
      var bookWorld=world();put(bookWorld,POS,bookState,books2);
      row.addProperty("last",last);row.addProperty("bookshelf_signal",bookState.getAnalogOutputSignal(bookWorld,POS,Direction.NORTH));
      signals.add(row);
    }
    out.add("signals",signals);
    System.out.println("PASS: "+hits.size()+" hits, "+bookshelves.size()+" bookshelf uses, "+shelves.size()+" shelf uses, "+
      chains.size()+" chain swaps, "+signals.size()+" signals");
  }

  static ItemStack randomStack(Random random,Item[] books,Item[] others){
    var item=random.nextBoolean()?books[random.nextInt(books.length)]:others[random.nextInt(others.length)];
    return make(item,1+random.nextInt(item.getDefaultMaxStackSize()),random.nextInt(6)==0?2:0);
  }
}
