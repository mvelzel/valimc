import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.*;
import net.minecraft.core.component.DataComponents;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.network.chat.Component;
import net.minecraft.server.level.ServerLevel;
import net.minecraft.server.level.ServerPlayer;
import net.minecraft.server.network.Filterable;
import net.minecraft.sounds.SoundEvent;
import net.minecraft.sounds.SoundSource;
import net.minecraft.world.InteractionHand;
import net.minecraft.world.InteractionResult;
import net.minecraft.world.MenuProvider;
import net.minecraft.world.entity.Entity;
import net.minecraft.world.entity.player.Abilities;
import net.minecraft.world.entity.player.Inventory;
import net.minecraft.world.entity.player.Player;
import net.minecraft.world.flag.FeatureFlagSet;
import net.minecraft.world.flag.FeatureFlags;
import net.minecraft.world.inventory.ContainerData;
import net.minecraft.world.inventory.LecternMenu;
import net.minecraft.world.item.*;
import net.minecraft.world.item.component.WritableBookContent;
import net.minecraft.world.item.component.WrittenBookContent;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.entity.*;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.gameevent.GameEvent;
import net.minecraft.world.level.redstone.Orientation;
import net.minecraft.world.phys.BlockHitResult;
import net.minecraft.world.phys.Vec3;

/**
 * Lecterns (VMC-032c6c), from pinned 26.3. `cases OUT`:
 *
 * - `uses`: a real `LecternBlock`'s `useItemOn` then, for a main-hand
 *   `TRY_WITH_EMPTY_HAND`, `useWithoutItem`, over lecterns with and without a
 *   book and random held stacks, hands and game modes: the outcome, whether
 *   the menu opened, the book placed, its page, the state, the hand and the
 *   sounds.
 * - `buttons`: `LecternMenu.clickMenuButton` over books of 0 to 12 pages, open
 *   at any page they allow, with random button ids, by players who may
 *   build or not: whether it was accepted, the page after, the pulse (the
 *   powered state, its scheduled tick, level event 1043), the book given and
 *   the state.
 * - `signals`: `getRedstoneSignal` over books and pages, and a lectern's
 *   analog output without `has_book`.
 */
public class LecternOracle {
  static final BlockPos POS = new BlockPos(-6, 70, 11);

  /** A level of one lectern; records sounds, level events and scheduled ticks. */
  static class World extends ServerLevel {
    Map<BlockPos,BlockState> states; Map<BlockPos,BlockEntity> entities; RegistryAccess access;
    List<JsonArray> events;
    private World(){super(null,null,null,null,null,null,false,0L,List.of(),false);}
    public BlockState getBlockState(BlockPos pos){return states.getOrDefault(pos,Blocks.AIR.defaultBlockState());}
    public BlockEntity getBlockEntity(BlockPos pos){return entities.get(pos);}
    public boolean isClientSide(){return false;}
    public RegistryAccess registryAccess(){return access;}
    public FeatureFlagSet enabledFeatures(){return FeatureFlags.DEFAULT_FLAGS;}
    public boolean setBlock(BlockPos pos,BlockState s,int flags,int limit){
      states.put(pos.immutable(),s);var entity=entities.get(pos);if(entity!=null)entity.setBlockState(s);return true;
    }
    public void playSound(Entity except,BlockPos pos,SoundEvent sound,SoundSource source,float volume,float pitch){
      var row=new JsonArray();row.add("sound");row.add(sound.location().toString());row.add(volume);row.add(pitch);
      events.add(row);
    }
    public void levelEvent(Entity except,int type,BlockPos pos,int data){
      var row=new JsonArray();row.add("level_event");row.add(type);row.add(data);events.add(row);
    }
    public void scheduleTick(BlockPos pos,Block block,int delay){
      var row=new JsonArray();row.add("tick");row.add(delay);events.add(row);
    }
    public void gameEvent(Holder<GameEvent> event,Vec3 at,GameEvent.Context context){}
    public void gameEvent(Entity entity,Holder<GameEvent> event,BlockPos pos){}
    public void sendBlockUpdated(BlockPos pos,BlockState old,BlockState current,int flags){}
    public void updateNeighborsAt(BlockPos pos,Block block){}
    public void updateNeighborsAt(BlockPos pos,Block block,Orientation orientation){}
    public void blockEntityChanged(BlockPos pos){}
    public void updateNeighbourForOutputSignal(BlockPos pos,Block block){}
  }

  /** The inventory a taken book goes to: it records the stack and takes it. */
  static class Given extends Inventory {
    ItemStack got;
    private Given(){super(null,null);}
    public boolean add(ItemStack stack){got=stack.copy();stack.setCount(0);return true;}
  }

  /** A player who uses blocks: its abilities, its hand, an inventory and the menu it opened. */
  static class User extends ServerPlayer {
    ItemStack held=ItemStack.EMPTY; Inventory items; boolean opened;
    private User(){super(null,null,null,null);}
    public ItemStack getItemInHand(InteractionHand hand){return held;}
    public Inventory getInventory(){return items;}
    public OptionalInt openMenu(MenuProvider provider){opened=true;return OptionalInt.empty();}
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

  static User user(boolean creative,boolean build,Inventory items)throws Exception{
    var user=(User)unsafe.allocateInstance(User.class);
    var abilities=new Abilities();abilities.instabuild=creative;abilities.mayBuild=build;
    var field=Player.class.getDeclaredField("abilities");field.setAccessible(true);field.set(user,abilities);
    user.items=items;
    return user;
  }

  /** A book stack: `writable` or `written` content of `pages` pages, or `none` (an item's own). */
  static ItemStack book(Item item,String content,int pages,int count){
    var stack=new ItemStack(item,count);
    if(content.equals("writable")){
      var list=new ArrayList<Filterable<String>>();for(int i=0;i<pages;i++)list.add(Filterable.passThrough("page "+i));
      stack.set(DataComponents.WRITABLE_BOOK_CONTENT,new WritableBookContent(list));
    }else if(content.equals("written")){
      var list=new ArrayList<Filterable<Component>>();for(int i=0;i<pages;i++)list.add(Filterable.passThrough(Component.literal("page "+i)));
      stack.set(DataComponents.WRITTEN_BOOK_CONTENT,new WrittenBookContent(Filterable.passThrough("T"),"A",0,list,true));
    }else if(content.equals("removed")){
      stack.remove(DataComponents.WRITABLE_BOOK_CONTENT);stack.remove(DataComponents.WRITTEN_BOOK_CONTENT);
    }
    return stack;
  }

  /** A stack as the check rebuilds it: item, count, content kind and page count. */
  static JsonElement describe(ItemStack stack){
    if(stack==null||stack.isEmpty())return JsonNull.INSTANCE;
    var row=new JsonArray();row.add(BuiltInRegistries.ITEM.getKey(stack.getItem()).toString());row.add(stack.getCount());
    var prototype=stack.getPrototype();
    var written=stack.get(DataComponents.WRITTEN_BOOK_CONTENT);var writable=stack.get(DataComponents.WRITABLE_BOOK_CONTENT);
    var writtenP=prototype.get(DataComponents.WRITTEN_BOOK_CONTENT);var writableP=prototype.get(DataComponents.WRITABLE_BOOK_CONTENT);
    String kind;int pages=0;
    if(written!=null&&!Objects.equals(written,writtenP)){kind="written";pages=written.pages().size();}
    else if(writable!=null&&!Objects.equals(writable,writableP)){kind="writable";pages=writable.pages().size();}
    else if(written==null&&writable==null&&(writtenP!=null||writableP!=null))kind="removed";
    else kind="none";
    row.add(kind);row.add(pages);
    return row;
  }

  static String outcome(InteractionResult result){
    if(result instanceof InteractionResult.TryEmptyHandInteraction)return "try_empty";
    if(result instanceof InteractionResult.Success success)
      return success.swingSource()==InteractionResult.SwingSource.SERVER_ONLY?"success_server":success.swingSource()==InteractionResult.SwingSource.NONE?"consume":"success";
    return "pass";
  }

  static JsonArray events(World world){var events=new JsonArray();world.events.forEach(events::add);return events;}

  static final List<Direction> HORIZONTAL=List.of(Direction.NORTH,Direction.SOUTH,Direction.WEST,Direction.EAST);
  static final String[] CONTENTS={"writable","written","none","removed"};

  static ItemStack randomBook(Random random,int count){
    var content=CONTENTS[random.nextInt(3)==0?2+random.nextInt(2):random.nextInt(2)];
    var item=content.equals("written")?Items.WRITTEN_BOOK:content.equals("writable")?Items.WRITABLE_BOOK:(random.nextBoolean()?Items.WRITABLE_BOOK:Items.WRITTEN_BOOK);
    return book(item,content,random.nextInt(4)==0?0:random.nextInt(13),count);
  }

  static int page(LecternBlockEntity entity)throws Exception{
    var field=LecternBlockEntity.class.getDeclaredField("page");field.setAccessible(true);return field.getInt(entity);
  }

  static void cases(JsonObject out)throws Exception{
    var random=new Random(6032L);
    var others=new Item[]{Items.STONE,Items.BOOK,Items.ENCHANTED_BOOK,Items.PAPER,Items.DIAMOND_SWORD};

    var uses=new JsonArray();
    for(int i=0;i<1500;i++){
      var facing=HORIZONTAL.get(random.nextInt(4));
      boolean hasBook=random.nextBoolean();
      var state=Blocks.LECTERN.defaultBlockState().setValue(LecternBlock.FACING,facing).setValue(LecternBlock.HAS_BOOK,hasBook);
      var entity=new LecternBlockEntity(POS,state);
      var world=world();world.states.put(POS,state);world.entities.put(POS,entity);entity.setLevel(world);
      ItemStack present=hasBook?randomBook(random,1):ItemStack.EMPTY;
      if(hasBook)entity.setBook(present.copy());
      world.events.clear();
      ItemStack held=switch(random.nextInt(4)){
        case 0->ItemStack.EMPTY;
        case 1->new ItemStack(others[random.nextInt(others.length)],1+random.nextInt(16));
        default->randomBook(random,1+random.nextInt(16));
      };
      boolean creative=random.nextInt(4)==0;
      var hand=random.nextInt(4)==0?InteractionHand.OFF_HAND:InteractionHand.MAIN_HAND;
      var user=user(creative,true,(Inventory)unsafe.allocateInstance(Given.class));
      var row=new JsonObject();
      row.addProperty("state",Block.getId(state));row.add("book",describe(present));
      row.add("held",describe(held));row.addProperty("creative",creative);
      row.addProperty("hand",hand==InteractionHand.MAIN_HAND?"main":"off");
      var copy=held.copy();user.held=copy;
      var hit=new BlockHitResult(Vec3.atCenterOf(POS),Direction.UP,POS,false);
      var first=state.useItemOn(copy,world,user,hand,hit);
      String result=first instanceof InteractionResult.TryEmptyHandInteraction&&hand==InteractionHand.MAIN_HAND
        ?"without_item:"+outcome(state.useWithoutItem(world,user,hit)):"item:"+outcome(first);
      row.addProperty("result",result);row.addProperty("opened",user.opened);
      row.add("book_after",describe(entity.getBook()));row.addProperty("page_after",page(entity));
      row.addProperty("state_after",Block.getId(world.getBlockState(POS)));
      row.add("held_after",describe(copy));row.add("events",events(world));
      uses.add(row);
    }
    out.add("uses",uses);

    var buttons=new JsonArray();
    var access_=LecternBlockEntity.class.getDeclaredField("bookAccess");access_.setAccessible(true);
    var data_=LecternBlockEntity.class.getDeclaredField("dataAccess");data_.setAccessible(true);
    var page_=LecternBlockEntity.class.getDeclaredField("page");page_.setAccessible(true);
    for(int i=0;i<2000;i++){
      var facing=HORIZONTAL.get(random.nextInt(4));
      var state=Blocks.LECTERN.defaultBlockState().setValue(LecternBlock.FACING,facing).setValue(LecternBlock.HAS_BOOK,true);
      var entity=new LecternBlockEntity(POS,state);
      var world=world();world.states.put(POS,state);world.entities.put(POS,entity);entity.setLevel(world);
      var present=randomBook(random,1);entity.setBook(present.copy());
      int pages=LecternBlockEntityPages.count(present);
      // Open at 0 (`setBook`) or a page it allows (`setPage`'s clamp).
      int start=random.nextInt(3)==0?0:Math.min(Math.max(random.nextInt(14),0),pages-1);
      page_.setInt(entity,start);
      world.events.clear();
      var menu=new LecternMenu(1,(net.minecraft.world.Container)access_.get(entity),(ContainerData)data_.get(entity));
      int button=switch(random.nextInt(6)){
        case 0->1;case 1->2;case 2->3;case 3->100+random.nextInt(16);case 4->random.nextInt(8)-2;default->90+random.nextInt(30);
      };
      boolean build=random.nextInt(4)!=0;
      var given=(Given)unsafe.allocateInstance(Given.class);
      var user=user(false,build,given);
      var row=new JsonObject();
      row.add("book",describe(present));row.addProperty("page",start);row.addProperty("button",button);
      row.addProperty("may_build",build);row.addProperty("state",Block.getId(state));
      row.addProperty("accepted",menu.clickMenuButton(user,button));
      row.addProperty("page_after",page(entity));row.add("book_after",describe(entity.getBook()));
      row.add("given",describe(given.got));row.addProperty("state_after",Block.getId(world.getBlockState(POS)));
      row.add("events",events(world));
      buttons.add(row);
    }
    out.add("buttons",buttons);

    var signals=new JsonArray();
    for(int i=0;i<600;i++){
      var present=randomBook(random,1);
      var state=Blocks.LECTERN.defaultBlockState().setValue(LecternBlock.HAS_BOOK,random.nextInt(6)!=0);
      var entity=new LecternBlockEntity(POS,state);
      var world=world();world.states.put(POS,state);world.entities.put(POS,entity);entity.setLevel(world);
      entity.setBook(present.copy());
      int pages=LecternBlockEntityPages.count(present);
      int page=random.nextInt(3)==0?0:Math.min(Math.max(random.nextInt(14),0),pages-1);
      page_.setInt(entity,page);
      var row=new JsonObject();row.add("book",describe(present));row.addProperty("page",page);
      row.addProperty("has_book",state.getValue(LecternBlock.HAS_BOOK));
      row.addProperty("signal",state.getAnalogOutputSignal(world,POS,Direction.NORTH));
      signals.add(row);
    }
    out.add("signals",signals);
  }

  /** `LecternBlockEntity.getPageCount`, which is private. */
  static class LecternBlockEntityPages {
    static int count(ItemStack book)throws Exception{
      var method=LecternBlockEntity.class.getDeclaredMethod("getPageCount",ItemStack.class);method.setAccessible(true);
      return (int)method.invoke(null,book);
    }
  }
}
