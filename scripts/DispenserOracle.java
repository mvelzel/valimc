import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.BlockPos;
import net.minecraft.core.Direction;
import net.minecraft.core.component.DataComponents;
import net.minecraft.core.dispenser.*;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.network.chat.Component;
import net.minecraft.server.level.ServerLevel;
import net.minecraft.tags.BlockTags;
import net.minecraft.util.RandomSource;
import net.minecraft.world.effect.MobEffectInstance;
import net.minecraft.world.entity.Entity;
import net.minecraft.world.entity.EntityTypes;
import net.minecraft.world.entity.decoration.ArmorStand;
import net.minecraft.world.entity.item.ItemEntity;
import net.minecraft.world.entity.projectile.arrow.SpectralArrow;
import net.minecraft.world.item.*;
import net.minecraft.world.item.alchemy.PotionContents;
import net.minecraft.world.item.alchemy.Potions;
import net.minecraft.world.item.component.ItemContainerContents;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.entity.DispenserBlockEntity;
import net.minecraft.world.level.block.entity.ShulkerBoxBlockEntity;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.phys.Vec3;

/**
 * What a dispenser does with each item (VMC-049a), from pinned 26.3: `facts OUT` asks
 * `DispenserBlock.getDispenseMethod` for every item's default stack and writes, for each item
 * whose behaviour is not the plain drop (`DefaultDispenseItemBehavior`): `equipment` (worn by a
 * living entity in front, `EquipmentDispenseItemBehavior`, with whether its `Equippable` is
 * dispensable), `projectile` (`ProjectileDispenseBehavior`: the entity it shoots, its power,
 * spread and level event, and where it starts from the dispenser's centre for each facing), or
 * the behaviour's class (registered ones, anonymous included, which ValiMC names by item).
 *
 * `cases OUT` (VMC-034z) lets a real dispenser (`DispenserBlock.dispenseFrom`, with its block
 * entity) use its items and tells what came of it: the cells written, the sounds, particles, level
 * and game events, what it let out and what its slots hold then.
 *
 * - items: one of every item, into the air over a stone floor (where its own code needs a whole
 *   server, as a spawn egg's does, `needs` says so);
 * - changes: shulker boxes, powder snow buckets, glowstone, water bottles and other potions, along
 *   every side, before blocks that take them, make room for them or neither;
 * - arrows: what every arrow flies as, its data (a spectral arrow's own `Duration` too) and what a
 *   spectral one gives the one it hurts.
 *
 * Usage: DispenserOracle facts|cases OUT
 */
public class DispenserOracle {
  public static void main(String[] args)throws Exception{
    if(args[0].equals("cases")){cases(Path.of(args[1]));return;}
    if(!args[0].equals("facts"))throw new IllegalArgumentException(args[0]);
    var level=HopperOracle.level();
    var method=DispenserBlock.class.getDeclaredMethod("getDispenseMethod",net.minecraft.world.level.Level.class,ItemStack.class);method.setAccessible(true);
    var defaultField=DispenserBlock.class.getDeclaredField("DEFAULT_BEHAVIOR");defaultField.setAccessible(true);
    var plain=defaultField.get(null);
    var configField=ProjectileDispenseBehavior.class.getDeclaredField("dispenseConfig");configField.setAccessible(true);
    var itemField=ProjectileDispenseBehavior.class.getDeclaredField("projectileItem");itemField.setAccessible(true);
    var items=new JsonObject();var counts=new TreeMap<String,Integer>();
    for(var item:BuiltInRegistries.ITEM){
      var stack=new ItemStack(item);if(stack.isEmpty())continue;
      var behaviour=method.invoke(Blocks.DISPENSER,level,stack);
      if(behaviour==plain)continue;
      var entry=new JsonObject();String kind;
      if(behaviour==EquipmentDispenseItemBehavior.INSTANCE){
        kind="equipment";entry.addProperty("dispensable",stack.get(DataComponents.EQUIPPABLE).dispensable());
      }else if(behaviour instanceof ProjectileDispenseBehavior projectile){
        kind="projectile";
        var config=(ProjectileItem.DispenseConfig)configField.get(projectile);var projectileItem=(ProjectileItem)itemField.get(projectile);
        var shot=projectileItem.asProjectile(level,Vec3.ZERO,stack,Direction.NORTH);
        entry.addProperty("entity",BuiltInRegistries.ENTITY_TYPE.getKey(shot.getType()).toString());
        entry.addProperty("power",Float.floatToIntBits(config.power()));
        entry.addProperty("uncertainty",Float.floatToIntBits(config.uncertainty()));
        entry.addProperty("event",config.overrideDispenseEvent().orElse(1002));
        var offsets=new JsonArray();
        for(var facing:Direction.values()){
          var source=new BlockSource(level,BlockPos.ZERO,Blocks.DISPENSER.defaultBlockState().setValue(DispenserBlock.FACING,facing),null);
          var at=config.positionFunction().getDispensePosition(source,facing);
          var row=new JsonArray();for(double v:new double[]{at.x()-0.5,at.y()-0.5,at.z()-0.5})row.add(v);offsets.add(row);
        }
        entry.add("offsets",offsets);
      }else{
        kind="registered";entry.addProperty("class",behaviour.getClass().getName());
      }
      var ordered=new JsonObject();ordered.addProperty("kind",kind);for(var e:entry.entrySet())ordered.add(e.getKey(),e.getValue());
      items.add(BuiltInRegistries.ITEM.getKey(item).getPath(),ordered);counts.merge(kind,1,Integer::sum);
    }
    var result=new JsonObject();result.add("items",items);
    Files.writeString(Path.of(args[1]),new GsonBuilder().disableHtmlEscaping().create().toJson(result)+"\n");
    System.out.println("PASS: dispense facts for "+items.size()+" items "+counts);
  }

  static final BlockPos AT=new BlockPos(4,70,-9);
  static HopperOracle.Probe level;

  static final class Victim extends ArmorStand{
    MobEffectInstance given;
    Victim(){super(EntityTypes.ARMOR_STAND,level);}
    @Override public boolean addEffect(MobEffectInstance effect,Entity source){given=effect;return true;}
  }

  /** One dispenser at `AT` using the only stack it holds. */
  static JsonObject use(Direction facing,BlockState front,BlockState below,ItemStack stack,boolean full)throws Exception{
    level.cells.clear();level.entities.clear();level.added=new ArrayList<>();level.log=null;
    level.things=new ArrayList<>();level.tickers=new ArrayList<>();level.tickerAt=new HashMap<>();
    var target=AT.relative(facing);
    if(below!=null)level.cells.put(target.below(),below);
    level.cells.put(target,front);
    if(front.hasBlockEntity())level.entities.put(target,((net.minecraft.world.level.block.EntityBlock)front.getBlock()).newBlockEntity(target,front));
    var state=Blocks.DISPENSER.defaultBlockState().setValue(DispenserBlock.FACING,facing);
    level.cells.put(AT,state);var entity=new DispenserBlockEntity(AT,state);entity.setLevel(level);level.entities.put(AT,entity);
    entity.setItem(0,stack);
    var row=new JsonObject();row.addProperty("item",HangingOracle.hex(stack));row.addProperty("facing",facing.get3DDataValue());
    row.addProperty("front",Block.getId(front));if(below!=null)row.addProperty("below",Block.getId(below));
    level.random=RandomSource.create(7);level.log=new JsonArray();level.writes=new JsonArray();
    var from=DispenserBlock.class.getDeclaredMethod("dispenseFrom",ServerLevel.class,BlockState.class,BlockPos.class);from.setAccessible(true);
    // With no room for what it leaves the other slots are full: the draw must fall on the first.
    if(full){for(int i=1;i<9;i++)entity.setItem(i,new ItemStack(Items.STONE,64));while(entity.getRandomSlot(level.random)!=0){}level.random=first(entity);}
    row.addProperty("full",full);
    // An egg's failure without a server is caught by its behaviour, which loses the egg.
    if(stack.getItem() instanceof SpawnEggItem){row.addProperty("needs","a server");return row;}
    try{from.invoke(Blocks.DISPENSER,level,state,AT);}
    catch(java.lang.reflect.InvocationTargetException e){row.addProperty("needs",e.getCause().toString());return row;}
    row.add("log",level.log);row.add("writes",level.writes);
    var slots=new JsonArray();for(int i=0;i<(full?1:9);i++)if(!entity.getItem(i).isEmpty())slots.add(HangingOracle.hex(entity.getItem(i)));row.add("slots",slots);
    var out=new JsonArray();
    for(var e:level.added)if(e instanceof ItemEntity item)out.add(HangingOracle.hex(item.getItem()));else out.add(BuiltInRegistries.ENTITY_TYPE.getKey(e.getType()).toString());
    row.add("out",out);
    var placed=level.entities.get(target);
    if(placed instanceof ShulkerBoxBlockEntity box){
      var held=new JsonArray();for(int i=0;i<27;i++)if(!box.getItem(i).isEmpty()){var a=new JsonArray();a.add(i);a.add(HangingOracle.hex(box.getItem(i)));held.add(a);}
      row.add("held",held);if(box.getCustomName()!=null)row.addProperty("name",box.getCustomName().getString());
    }
    return row;
  }

  /** Whether `front` stays where it is, over `below` or, before the top, the dispenser. */
  static boolean stands(Direction facing,BlockState front,BlockState below){
    level.cells.clear();var target=AT.relative(facing);
    level.cells.put(target.below(),facing==Direction.UP?Blocks.DISPENSER.defaultBlockState():below);level.cells.put(target,front);
    return front.canSurvive(level,target);
  }

  /** A random whose first draw of a slot is the first one. */
  static RandomSource first(DispenserBlockEntity entity){
    for(long seed=0;;seed++)if(entity.getRandomSlot(RandomSource.create(seed))==0)return RandomSource.create(seed);
  }

  static void cases(Path path)throws Exception{
    level=HopperOracle.level();HangingOracle.registries=level.registryAccess();
    var result=new JsonObject();var air=Blocks.AIR.defaultBlockState();var stone=Blocks.STONE.defaultBlockState();
    var items=new JsonArray();int whole=0;
    for(var item:BuiltInRegistries.ITEM){
      var stack=new ItemStack(item);if(stack.isEmpty())continue;
      var row=use(Direction.EAST,air,stone,stack,false);row.addProperty("item",BuiltInRegistries.ITEM.getKey(item).getPath());items.add(row);
      if(!row.has("needs"))whole++;
    }
    result.add("items",items);

    var fronts=new ArrayList<BlockState>(List.of(air,stone,Blocks.WATER.defaultBlockState(),Blocks.LAVA.defaultBlockState(),
      Blocks.WATER.defaultBlockState().setValue(LiquidBlock.LEVEL,3),Blocks.SHORT_GRASS.defaultBlockState(),Blocks.DEAD_BUSH.defaultBlockState(),
      Blocks.FERN.defaultBlockState(),Blocks.FIRE.defaultBlockState(),Blocks.CAVE_AIR.defaultBlockState(),Blocks.LIGHT.defaultBlockState(),
      Blocks.OAK_SLAB.defaultBlockState(),Blocks.TORCH.defaultBlockState(),Blocks.SHULKER_BOX.defaultBlockState(),
      Blocks.POWDER_SNOW.defaultBlockState(),Blocks.MUD.defaultBlockState(),Blocks.GRASS_BLOCK.defaultBlockState()));
    for(int i=1;i<=8;i++)fronts.add(Blocks.SNOW.defaultBlockState().setValue(SnowLayerBlock.LAYERS,i));
    for(int i=0;i<=4;i++)fronts.add(Blocks.RESPAWN_ANCHOR.defaultBlockState().setValue(RespawnAnchorBlock.CHARGE,i));
    for(var block:BuiltInRegistries.BLOCK.getTagOrEmpty(BlockTags.CONVERTIBLE_TO_MUD))fronts.add(block.value().defaultBlockState());
    var filled=new ItemStack(Items.SHULKER_BOX);
    filled.set(DataComponents.CONTAINER,ItemContainerContents.fromItems(List.of(new ItemStack(Items.APPLE,3),ItemStack.EMPTY,new ItemStack(Items.STICK,64))));
    filled.set(DataComponents.CUSTOM_NAME,Component.literal("Kit"));
    var water=PotionContents.createItemStack(Items.POTION,Potions.WATER);
    var stacks=new ArrayList<ItemStack>(List.of(filled,new ItemStack(Items.POWDER_SNOW_BUCKET),new ItemStack(Items.GLOWSTONE),new ItemStack(Items.GLOWSTONE,5),
      water,water.copyWithCount(3),new ItemStack(Items.POTION),PotionContents.createItemStack(Items.POTION,Potions.SWIFTNESS)));
    var dyed=new ArrayList<ItemStack>();Items.DYED_SHULKER_BOX.forEach(item->dyed.add(new ItemStack(item)));
    var changes=new JsonArray();
    for(var facing:Direction.values())for(var front:fronts){
      for(var stack:stacks)for(var below:List.of(air,Blocks.MOSS_BLOCK.defaultBlockState()))for(boolean full:new boolean[]{false,true})
        if((facing!=Direction.UP||below==air)&&stands(facing,front,below))changes.add(use(facing,front,facing==Direction.UP?null:below,stack.copy(),full));
      if(front==air)for(var stack:dyed)changes.add(use(facing,front,facing==Direction.UP?null:air,stack.copy(),false));
    }
    result.add("changes",changes);

    var arrows=new JsonArray();
    var tipped=PotionContents.createItemStack(Items.TIPPED_ARROW,Potions.POISON);
    for(var stack:List.of(new ItemStack(Items.ARROW),tipped,new ItemStack(Items.SPECTRAL_ARROW)))for(int duration:new int[]{-1,0,77,200}){
      var shot=((ArrowItem)stack.getItem()).asProjectile(level,new Vec3(1.5,70.25,-3.5),stack.copyWithCount(4),Direction.UP);
      shot.setUUID(new java.util.UUID(3,4));
      if(duration>=0){if(!stack.is(Items.SPECTRAL_ARROW))continue;var tag=HangingOracle.saved(shot);tag.putInt("Duration",duration);HangingOracle.load(shot,tag);}
      var row=new JsonObject();row.addProperty("item",HangingOracle.hex(stack));row.addProperty("type",BuiltInRegistries.ENTITY_TYPE.getKey(shot.getType()).toString());
      row.addProperty("save",HangingOracle.hex(HangingOracle.saved(shot)));
      if(shot instanceof SpectralArrow){
        var hurt=SpectralArrow.class.getDeclaredMethod("doPostHurtEffects",net.minecraft.world.entity.LivingEntity.class);hurt.setAccessible(true);
        var victim=new Victim();hurt.invoke(shot,victim);var e=victim.given;
        var given=new JsonArray();given.add(e.getEffect().getRegisteredName());given.add(e.getDuration());given.add(e.getAmplifier());given.add(e.isAmbient());given.add(e.isVisible());given.add(e.showIcon());
        row.add("gives",given);
      }
      arrows.add(row);
    }
    result.add("arrows",arrows);
    Files.writeString(path,new GsonBuilder().disableHtmlEscaping().create().toJson(result)+"\n");
    System.out.println("PASS: "+whole+" of "+items.size()+" items dispensed, "+changes.size()+" changes, "+arrows.size()+" arrows");
  }
}
