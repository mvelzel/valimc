import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.*;
import net.minecraft.core.component.DataComponents;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.core.registries.Registries;
import net.minecraft.server.level.ServerLevel;
import net.minecraft.server.level.ServerPlayer;
import net.minecraft.sounds.SoundEvent;
import net.minecraft.sounds.SoundSource;
import net.minecraft.stats.Stat;
import net.minecraft.stats.Stats;
import net.minecraft.util.RandomSource;
import net.minecraft.world.InteractionHand;
import net.minecraft.world.InteractionResult;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.player.*;
import net.minecraft.world.food.FoodData;
import net.minecraft.world.item.*;
import net.minecraft.world.item.alchemy.*;
import net.minecraft.world.item.component.DyedItemColor;
import net.minecraft.world.level.Level;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.entity.BannerPatternLayers;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.gameevent.GameEvent;
import net.minecraft.world.level.levelgen.LegacyRandomSource;
import net.minecraft.world.level.material.FluidState;
import net.minecraft.world.phys.*;

/**
 * Uses of cakes, candle cakes, flower pots, cauldrons, redstone ore and copper
 * golem statues (VMC-043m2) by a hand (VMC-005e), from pinned 26.3: each real block's `useItemOn` then, for
 * the main hand's `TRY_WITH_EMPTY_HAND`, `useWithoutItem`, with every item
 * and with dyed, patterned and potion stacks. `cases OUT` records whether the
 * use ended, the block then, the hand's stack, what the inventory gained,
 * the sound, the statistics, the slice eaten and whether a golem woke.
 */
public class HandUseOracle {
  static final BlockPos POS = new BlockPos(3, 64, -5);

  static class World extends ServerLevel {
    BlockState state; boolean submerged,woken; RandomSource random; String sound;
    private World(){super(null,null,null,null,null,null,false,0L,List.of(),false);}
    public BlockState getBlockState(BlockPos pos){
      return pos.equals(POS)?state:pos.equals(POS.above())&&submerged?Blocks.WATER.defaultBlockState():Blocks.AIR.defaultBlockState();
    }
    public FluidState getFluidState(BlockPos pos){return getBlockState(pos).getFluidState();}
    public boolean isClientSide(){return false;}
    public RandomSource getRandom(){return random;}
    public boolean setBlock(BlockPos pos,BlockState s,int flags,int limit){if(flags!=3)throw new IllegalStateException("flags "+flags);state=s;return true;}
    public boolean removeBlock(BlockPos pos,boolean moved){state=state.getFluidState().createLegacyBlock();return true;}
    public boolean addFreshEntity(Entity e){woken=true;return true;}
    public net.minecraft.world.level.block.entity.BlockEntity getBlockEntity(BlockPos pos){
      return state.is(net.minecraft.tags.BlockTags.COPPER_GOLEM_STATUES)?new Statue(pos,state):null;
    }
    public void playSound(Entity except,BlockPos pos,SoundEvent s,SoundSource source,float volume,float pitch){
      if(except!=null||source!=SoundSource.BLOCKS||volume!=1f||pitch!=1f)throw new IllegalStateException("sound");
      sound=s.location().toString();
    }
    public void gameEvent(Holder<GameEvent> event,Vec3 at,GameEvent.Context context){}
    public void addParticle(net.minecraft.core.particles.ParticleOptions p,double x,double y,double z,double dx,double dy,double dz){}
  }

  /** A statue whose golem needs no level (its place is a region test's). */
  static class Statue extends net.minecraft.world.level.block.entity.CopperGolemStatueBlockEntity {
    Statue(BlockPos pos,BlockState state){super(pos,state);}
    public net.minecraft.world.entity.animal.golem.CopperGolem removeStatue(BlockState state){
      try{return (net.minecraft.world.entity.animal.golem.CopperGolem)unsafe.allocateInstance(net.minecraft.world.entity.animal.golem.CopperGolem.class);}
      catch(InstantiationException e){throw new RuntimeException(e);}
    }
  }

  static class User extends ServerPlayer {
    World world; EnumMap<InteractionHand,ItemStack> hands; Inventory bag; FoodData food; JsonArray stats;
    private User(){super(null,null,null,null);}
    public ServerLevel level(){return world;}
    public Inventory getInventory(){return bag;}
    public FoodData getFoodData(){return food;}
    public ItemStack getItemInHand(InteractionHand hand){return hands.get(hand);}
    public void setItemInHand(InteractionHand hand,ItemStack stack){hands.put(hand,stack);}
    public boolean addItem(ItemStack stack){return bag.add(stack);}
    public Direction getDirection(){return Direction.NORTH;}
    public float getYRot(){return 0f;}
    public boolean isSecondaryUseActive(){return false;}
    public void awardStat(Stat<?> stat,int count){awardStat(stat);}
    public void awardStat(Stat<?> stat){
      if(stat.getType()==Stats.ITEM_USED)stats.add("used");
      else stats.add(((net.minecraft.resources.Identifier)stat.getValue()).toString());
    }
  }

  /** An inventory with room for anything, that notes what it is given. */
  static class Bag extends Inventory {
    JsonElement gained=JsonNull.INSTANCE;
    Bag(Player player){super(player,new EntityEquipment());}
    public boolean contains(ItemStack stack){return false;}
    public boolean add(ItemStack stack){gained=stack(stack);return true;}
  }

  static sun.misc.Unsafe unsafe;
  static RegistryAccess access;

  static JsonElement stack(ItemStack stack){
    if(stack.isEmpty())return JsonNull.INSTANCE;
    var row=new JsonArray();row.add(BuiltInRegistries.ITEM.getKey(stack.getItem()).toString());row.add(stack.getCount());
    var potion=stack.get(DataComponents.POTION_CONTENTS);
    row.add(potion==null||potion.potion().isEmpty()?null:potion.potion().get().getRegisteredName());
    row.add(stack.has(DataComponents.DYED_COLOR));
    var patterns=stack.get(DataComponents.BANNER_PATTERNS);
    row.add(patterns==null?0:patterns.layers().size());
    return row;
  }

  public static void main(String[] args)throws Exception {
    access=NetworkRegistries.load(MiningToolOracle.initialize());
    var f=sun.misc.Unsafe.class.getDeclaredField("theUnsafe");f.setAccessible(true);unsafe=(sun.misc.Unsafe)f.get(null);
    var states=new ArrayList<BlockState>();var brief=new ArrayList<BlockState>();
    for(var block:BuiltInRegistries.BLOCK){
      boolean all=block instanceof CakeBlock||block instanceof CandleCakeBlock||block instanceof FlowerPotBlock
        ||block instanceof AbstractCauldronBlock||block instanceof RedStoneOreBlock;
      if(all)states.addAll(block.getStateDefinition().getPossibleStates());
      if(block instanceof CopperGolemStatueBlock)for(var state:block.getStateDefinition().getPossibleStates())
        if(state.getValue(CopperGolemStatueBlock.FACING)==Direction.NORTH&&(!state.getValue(CopperGolemStatueBlock.WATERLOGGED)
            ||state.getValue(CopperGolemStatueBlock.POSE)==CopperGolemStatueBlock.Pose.STAR))states.add(state);
    }
    // Every item on one state of each kind; the odd stacks on every state.
    for(var state:states){
      var b=state.getBlock();
      if(state==Blocks.CAKE.defaultBlockState()||b==Blocks.CANDLE_CAKE||b==Blocks.FLOWER_POT||b==Blocks.POTTED_DANDELION
        ||b instanceof AbstractCauldronBlock||b==Blocks.REDSTONE_ORE
        ||state==Blocks.COPPER_GOLEM_STATUE.weathering().unaffected().defaultBlockState()
        ||state==Blocks.COPPER_GOLEM_STATUE.weathering().exposed().defaultBlockState()
        ||state==Blocks.COPPER_GOLEM_STATUE.waxed().unaffected().defaultBlockState())brief.add(state);
    }
    var odd=new ArrayList<ItemStack>();
    odd.add(ItemStack.EMPTY);
    for(var item:new Item[]{Items.LEATHER_CHESTPLATE,Items.LEATHER_HORSE_ARMOR,Items.WOLF_ARMOR,Items.STONE}){
      var dyed=new ItemStack(item);dyed.set(DataComponents.DYED_COLOR,new DyedItemColor(0x336699));odd.add(dyed);
    }
    var patterns=access.lookupOrThrow(Registries.BANNER_PATTERN);
    for(int layers=1;layers<=3;layers++)for(int count:new int[]{1,5}){
      var builder=new BannerPatternLayers.Builder();
      for(int i=0;i<layers;i++)builder.add(patterns.getOrThrow(BannerPatterns()),DyeColor.byId(i));
      var banner=new ItemStack(BuiltInRegistries.ITEM.getValue(net.minecraft.resources.Identifier.withDefaultNamespace("white_banner")),count);
      banner.set(DataComponents.BANNER_PATTERNS,builder.build());odd.add(banner);
    }
    for(var potion:List.of(Potions.WATER,Potions.AWKWARD,Potions.HEALING))for(var item:new Item[]{Items.POTION,Items.SPLASH_POTION})
      odd.add(PotionContents.createItemStack(item,potion));
    for(var item:new Item[]{Items.BUCKET,Items.WATER_BUCKET,Items.LAVA_BUCKET,Items.POWDER_SNOW_BUCKET,Items.GLASS_BOTTLE,Items.DANDELION,Items.FLINT_AND_STEEL,Items.HONEYCOMB,Items.IRON_AXE}){
      odd.add(new ItemStack(item));if(item.getDefaultMaxStackSize()>1)odd.add(new ItemStack(item,7));
    }
    var random=new Random(5L);var rows=new JsonArray();
    for(var state:brief)for(var item:BuiltInRegistries.ITEM)if(item!=Items.AIR)rows.add(row(state,new ItemStack(item),random));
    for(var state:states)for(var held:odd)for(int i=0;i<6;i++)rows.add(row(state,held.copy(),random));
    var out=new JsonObject();out.addProperty("version","26.3");out.add("cases",rows);
    Files.writeString(Path.of(args[1]),new Gson().toJson(out)+"\n");
    System.out.println("PASS: "+rows.size()+" uses of "+states.size()+" states");
  }

  static net.minecraft.resources.ResourceKey<net.minecraft.world.level.block.entity.BannerPattern> BannerPatterns(){
    return net.minecraft.world.level.block.entity.BannerPatterns.STRIPE_TOP;
  }

  static JsonObject row(BlockState state,ItemStack held,Random random)throws Exception {
    var world=(World)unsafe.allocateInstance(World.class);
    world.state=state;world.submerged=random.nextInt(4)==0;world.random=new LegacyRandomSource(3L);
    boolean creative=random.nextInt(4)==0,hungry=random.nextBoolean();
    var hand=random.nextInt(4)==0?InteractionHand.OFF_HAND:InteractionHand.MAIN_HAND;
    var user=(User)unsafe.allocateInstance(User.class);
    user.world=world;user.stats=new JsonArray();user.food=new FoodData();
    if(hungry)user.food.setFoodLevel(10);
    int before=user.food.getFoodLevel();
    var abilities=new Abilities();abilities.instabuild=creative;abilities.invulnerable=creative;
    set(user,"abilities",abilities);set(user,"foodData",user.food);
    var bag=new Bag(user);user.bag=bag;
    user.hands=new EnumMap<>(InteractionHand.class);
    for(var h:InteractionHand.values())user.hands.put(h,ItemStack.EMPTY);
    // What an axe wears goes through a server's triggers.
    if(held.is(net.minecraft.tags.ItemTags.AXES))held.set(DataComponents.UNBREAKABLE,net.minecraft.util.Unit.INSTANCE);
    user.hands.put(hand,held);
    var row=new JsonObject();
    row.addProperty("state",Block.getId(state));row.add("held",stack(held));
    row.addProperty("hand",hand==InteractionHand.MAIN_HAND?"main":"off");
    row.addProperty("creative",creative);row.addProperty("can_eat",creative||hungry);row.addProperty("submerged",world.submerged);
    var hit=new BlockHitResult(new Vec3(POS.getX()+0.5,POS.getY()+0.25,POS.getZ()),Direction.NORTH,POS,false);
    InteractionResult result;boolean spilled=false;
    result=state.useItemOn(held,world,user,hand,hit);
    if(result instanceof InteractionResult.TryEmptyHandInteraction&&hand==InteractionHand.MAIN_HAND){
      try{result=state.useWithoutItem(world,user,hit);}
      catch(NullPointerException e){
        // The eaten candle cake's drops need a server's loot tables.
        if(Arrays.stream(e.getStackTrace()).noneMatch(t->t.getMethodName().equals("dropResources")))throw e;
        spilled=true;result=InteractionResult.SUCCESS;
      }
    }
    row.addProperty("ended",result.consumesAction());row.addProperty("to",Block.getId(world.state));
    row.addProperty("sound",world.sound);row.add("stats",user.stats);row.add("after",stack(user.hands.get(hand)));
    row.add("gained",bag.gained);row.addProperty("eaten",user.food.getFoodLevel()!=before);row.addProperty("spilled",spilled);
    row.addProperty("woken",world.woken);
    return row;
  }

  static void set(User user,String name,Object value)throws Exception {
    var field=Player.class.getDeclaredField(name);field.setAccessible(true);field.set(user,value);
  }
}
