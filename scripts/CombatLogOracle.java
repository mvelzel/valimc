import com.google.gson.*;
import com.mojang.serialization.JsonOps;
import java.nio.file.*;
import java.util.*;
import net.minecraft.SharedConstants;
import net.minecraft.core.*;
import net.minecraft.core.component.DataComponents;
import net.minecraft.core.registries.*;
import net.minecraft.data.registries.VanillaRegistries;
import net.minecraft.network.chat.*;
import net.minecraft.resources.*;
import net.minecraft.server.Bootstrap;
import net.minecraft.server.level.ServerLevel;
import net.minecraft.world.damagesource.*;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.player.Player;
import net.minecraft.world.item.*;
import net.minecraft.world.level.*;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.state.BlockState;

/**
 * VMC-097i: the death messages of Mojang's own `CombatTracker` over random hurts: falls after a
 * push, off ladders and vines and in water, named weapons, kill credit, and rests that end a fight.
 */
public class CombatLogOracle {
  static class World extends ServerLevel {
    BlockState state;
    World(){super(null,null,null,null,null,null,false,0L,List.of(),false);}
    public BlockState getBlockState(BlockPos p){return state;}
  }
  static class Body extends Player {
    World world;String name;boolean alive,wet;ItemStack held;LivingEntity credit;
    private Body(){super(null,null);}
    public GameType gameMode(){return GameType.SURVIVAL;}
    public Level level(){return world;}
    public boolean isAlive(){return alive;}
    public boolean isInWater(){return wet;}
    public Optional<BlockPos> getLastClimbablePos(){return world.state==null?Optional.empty():Optional.of(BlockPos.ZERO);}
    public Component getDisplayName(){return Component.literal(name);}
    public ItemStack getMainHandItem(){return held;}
    public LivingEntity getKillCredit(){return credit;}
  }
  // Before the blocks below.
  static{SharedConstants.tryDetectVersion();Bootstrap.bootStrap();}
  static final String[] FOES={"Alex","Zombie","Steve"};
  static final Block[] CLIMBED={Blocks.LADDER,Blocks.OAK_TRAPDOOR,Blocks.VINE,Blocks.WEEPING_VINES,Blocks.WEEPING_VINES_PLANT,Blocks.TWISTING_VINES,Blocks.TWISTING_VINES_PLANT,Blocks.SCAFFOLDING,Blocks.CAVE_VINES};
  static final List<ResourceKey<DamageType>> TYPES=List.of(DamageTypes.FALL,DamageTypes.FALL,DamageTypes.FALL,DamageTypes.ENDER_PEARL,DamageTypes.STALAGMITE,DamageTypes.FELL_OUT_OF_WORLD,DamageTypes.CACTUS,DamageTypes.LAVA,DamageTypes.MOB_ATTACK,DamageTypes.PLAYER_ATTACK,DamageTypes.ARROW,DamageTypes.IN_WALL,DamageTypes.DROWN,DamageTypes.PLAYER_EXPLOSION);
  public static void main(String[] args)throws Exception{
    // The blocks' tags too.
    var world=MiningToolOracle.initialize();var lookup=world.lookupOrThrow(Registries.DAMAGE_TYPE);
    try(var resources=new net.minecraft.server.packs.resources.MultiPackResourceManager(net.minecraft.server.packs.PackType.SERVER_DATA,List.of(net.minecraft.server.packs.repository.ServerPacksSource.createVanillaPackSource().fullResources()))){
      var tags=net.minecraft.tags.TagLoader.loadTagsForRegistry(resources,Registries.DAMAGE_TYPE,(id,required)->lookup.get(ResourceKey.create(Registries.DAMAGE_TYPE,id)));
      var bind=Holder.Reference.class.getDeclaredMethod("bindTags",Collection.class);bind.setAccessible(true);
      for(var type:lookup.listElements().toList()){var its=new ArrayList<net.minecraft.tags.TagKey<DamageType>>();tags.forEach((tag,holders)->{if(holders.contains(type))its.add(tag);});bind.invoke(type,its);}
    }
    var field=sun.misc.Unsafe.class.getDeclaredField("theUnsafe");field.setAccessible(true);var u=(sun.misc.Unsafe)field.get(null);
    var foes=new ArrayList<Body>();
    for(var name:FOES){var f=(Body)u.allocateInstance(Body.class);f.name=name;f.held=ItemStack.EMPTY;foes.add(f);}
    var ops=RegistryOps.create(JsonOps.INSTANCE,world);var random=new Random(97);var out=new JsonArray();int messages=0;var keys=new TreeSet<String>();
    for(int s=0;s<1500;s++){
      var body=(Body)u.allocateInstance(Body.class);body.world=(World)u.allocateInstance(World.class);body.name="Victim";body.alive=true;
      var tracker=new CombatTracker(body);body.tickCount=1+random.nextInt(50);
      // Each keeps its weapon: ValiMC names the one it hit with, vanilla the one it holds at the death.
      for(var foe:foes){foe.held=random.nextInt(3)==0?new ItemStack(Items.IRON_SWORD):ItemStack.EMPTY;if(!foe.held.isEmpty()&&random.nextBoolean())foe.held.set(DataComponents.CUSTOM_NAME,Component.literal("Fang"));}
      var hurts=new JsonArray();int count=1+random.nextInt(5);
      for(int i=0;i<count;i++){
        body.tickCount+=switch(random.nextInt(5)){case 0->101+random.nextInt(260);case 1->99+random.nextInt(4);case 2->299+random.nextInt(4);default->random.nextInt(60);};
        var type=TYPES.get(random.nextInt(TYPES.size()));var row=new JsonObject();
        var climbed=random.nextInt(3)==0?CLIMBED[random.nextInt(CLIMBED.length)]:null;
        body.world.state=climbed==null?null:climbed.defaultBlockState();body.wet=random.nextInt(4)==0;
        body.fallDistance=random.nextInt(3)==0?0:(float)(random.nextInt(48)/4.0);
        float damage=(float)(1+random.nextInt(28)/2.0);
        Body foe=random.nextInt(5)<2?foes.get(random.nextInt(3)):null;
        boolean loose=foe==null&&type==DamageTypes.ARROW;
        // An arrow nobody shot is only the direct entity.
        var source=new DamageSource(lookup.getOrThrow(type),loose?foes.get(1):foe,foe);
        row.addProperty("type",type.identifier().getPath());row.addProperty("tick",body.tickCount);row.addProperty("damage",(double)damage);row.addProperty("fall",body.fallDistance);
        row.addProperty("block",climbed==null?-1:Block.getId(body.world.state));row.addProperty("wet",body.wet);
        if(foe!=null||loose){row.addProperty("by",loose?FOES[1]:foe.name);row.addProperty("living",foe!=null);row.addProperty("weapon",foe==null||foe.held.isEmpty()?0:foe.held.has(DataComponents.CUSTOM_NAME)?2:1);}
        tracker.recordDamage(source,damage);
        body.credit=random.nextInt(3)==0?foes.get(random.nextInt(3)):null;
        var json=ComponentSerialization.CODEC.encodeStart(ops,tracker.getDeathMessage()).getOrThrow().getAsJsonObject();
        // An item's name is compared by its text.
        var with=new JsonArray();for(var w:json.getAsJsonArray("with"))with.add(w.isJsonObject()?"[item]":w.getAsString());
        row.addProperty("credit",body.credit==null?"":body.credit.getDisplayName().getString());row.add("key",json.get("translate"));row.add("with",with);
        keys.add(json.get("translate").getAsString());hurts.add(row);messages++;
        if(random.nextInt(12)==0){body.alive=false;tracker.recheckStatus();body.alive=true;row.addProperty("died",true);}
      }
      out.add(hurts);
    }
    var root=new JsonObject();root.addProperty("version","26.3");root.add("scenes",out);
    Files.writeString(Path.of(args[0]),new Gson().toJson(root));
    System.out.println("PASS: "+messages+" death messages of the actual CombatTracker, "+keys.size()+" different: "+keys);
  }
}
