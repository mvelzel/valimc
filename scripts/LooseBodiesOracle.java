import com.google.gson.*;
import java.lang.reflect.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.*;
import net.minecraft.core.particles.*;
import net.minecraft.core.registries.*;
import net.minecraft.server.level.*;
import net.minecraft.sounds.*;
import net.minecraft.util.RandomSource;
import net.minecraft.world.damagesource.*;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.item.*;
import net.minecraft.world.entity.player.Player;
import net.minecraft.world.flag.FeatureFlags;
import net.minecraft.world.item.*;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.block.state.properties.*;
import net.minecraft.world.level.border.WorldBorder;
import net.minecraft.world.level.chunk.*;
import net.minecraft.world.level.gameevent.GameEvent;
import net.minecraft.world.level.gamerules.GameRules;
import net.minecraft.world.phys.*;

/**
 * Actual ItemEntity, ExperienceOrb, PrimedTnt and FallingBlockEntity ticks
 * (VMC-097k) with everything the blocks around do to them: collision, bounce,
 * currents, cobwebs, powder snow, honey, bubble columns, and the push of an
 * item or orb out of a block. No peers, damage, merging or landing. Every
 * tick's state before and after is written, with the draws it used.
 * Usage: LooseBodiesOracle OUT.json
 */
public class LooseBodiesOracle {
 static class World extends MinecartOracle.World {
  Player target;long time;
  public long getGameTime(){return time;}
  JsonArray bubbles;JsonArray mushrooms;int particles;
  public Player getNearestPlayer(Entity e,double range){return target!=null&&target.distanceToSqr(e)<range*range?target:null;}
  // Two splashes and two bubbles over the cell (sendBubbleColumnParticles).
  public <T extends ParticleOptions> int sendParticles(T o,double x,double y,double z,int n,double a,double b,double c,double s){
   if(o==ParticleTypes.SPLASH||o==ParticleTypes.BUBBLE)if(particles++%4==0)bubbles.add(MinecartOracle.cell(BlockPos.containing(x,y-1,z)));
   return 0;}
  public void playSound(Entity e,double x,double y,double z,SoundEvent s,SoundSource source,float volume,float pitch){
   if(s==SoundEvents.SHELF_MUSHROOM_BOUNCE)mushrooms.add(MinecartOracle.cell(BlockPos.containing(x,y,z)));}
 }
 static JsonElement splash;static boolean bounced;static Double fell;
 static void event(Holder<GameEvent> e){if(e.equals(GameEvent.BOUNCE))bounced=true;}
 static class Item extends ItemEntity {
  Item(World w){super(EntityTypes.ITEM,w);setItem(new ItemStack(Items.STONE,3));}
  protected void doWaterSplashEffect(){splash=MinecartOracle.vec(getDeltaMovement());}
  public void gameEvent(Holder<GameEvent> e){event(e);}
 }
 static class Orb extends ExperienceOrb {
  Orb(World w){super(EntityTypes.EXPERIENCE_ORB,w);}
  protected void doWaterSplashEffect(){splash=MinecartOracle.vec(getDeltaMovement());}
  public void gameEvent(Holder<GameEvent> e){event(e);}
 }
 static class Tnt extends PrimedTnt {
  Tnt(World w){super(EntityTypes.TNT,w);setFuse(10_000);}
  protected void doWaterSplashEffect(){splash=MinecartOracle.vec(getDeltaMovement());}
  public void gameEvent(Holder<GameEvent> e){event(e);}
 }
 static class Falling extends FallingBlockEntity {
  Falling(World w){super(EntityTypes.FALLING_BLOCK,w);}
  protected void doWaterSplashEffect(){splash=MinecartOracle.vec(getDeltaMovement());}
  public void gameEvent(Holder<GameEvent> e){event(e);}
  public boolean causeFallDamage(double d,float m,DamageSource s){fell=d;return false;}
 }
 static Field spared,stuck,first,random,following,cancel,state;
 static JsonArray draws;static final Random chance=new Random(97);
 static RandomSource tape(){
  return (RandomSource)Proxy.newProxyInstance(RandomSource.class.getClassLoader(),new Class<?>[]{RandomSource.class},(proxy,method,args)->{
   if(!method.getName().equals("nextFloat"))throw new AssertionError("Unexpected RNG call: "+method.getName());
   int draw=chance.nextInt(1<<24);draws.add(draw);return draw/16777216f;});
 }
 static JsonObject state(Entity e)throws Exception{
  var o=new JsonObject();o.add("position",MinecartOracle.vec(e.position()));o.add("velocity",MinecartOracle.vec(e.getDeltaMovement()));
  o.addProperty("on_ground",e.onGround());o.addProperty("no_gravity",e.isNoGravity());o.add("stuck",MinecartOracle.vec((Vec3)stuck.get(e)));
  o.addProperty("wet",BoatOracle.wet(e));o.addProperty("lava",e.isInLava());o.addProperty("first",first.getBoolean(e));o.addProperty("fall",(double)e.fallDistance);o.addProperty("removed",e.isRemoved());return o;
 }
 record Start(String kind,Vec3 position,Vec3 velocity,boolean still){}
 static Start at(String kind,double x,double y,double z,double vx,double vy,double vz){return new Start(kind,new Vec3(x,y,z),new Vec3(vx,vy,vz),false);}
 static final List<String> KINDS=List.of("item","orb","tnt","falling_block");
 static JsonArray scenes=new JsonArray();static World world;static Player player;static int count=0;
 static void run(String name,Map<BlockPos,BlockState> blocks,int ticks,boolean follow,List<Start> starts)throws Exception{
  world.blocks=new HashMap<>(blocks);world.entities=new ArrayList<>();world.target=follow?player:null;
  var scene=new JsonObject();scene.addProperty("name",name);
  var cells=new JsonArray();blocks.forEach((p,s)->{var c=MinecartOracle.cell(p);c.add(Block.getId(s));cells.add(c);});scene.add("blocks",cells);
  var bodies=new ArrayList<Entity>();var kinds=new JsonArray();
  for(var s:starts){
   Entity e=switch(s.kind){case "item"->new Item(world);case "orb"->new Orb(world);case "tnt"->new Tnt(world);default->new Falling(world);};
   if(e instanceof Falling){state.set(e,Blocks.SAND.defaultBlockState());cancel.setBoolean(e,true);}
   e.setPos(s.position);e.setDeltaMovement(s.velocity);e.setNoGravity(s.still);spared.setBoolean(e,true);e.setOldPosAndRot();bodies.add(e);kinds.add(s.kind);}
  scene.add("kinds",kinds);var steps=new JsonArray();
  for(int tick=0;tick<ticks;tick++){
   var row=new JsonArray();
   for(var e:bodies){
    if(e.isRemoved()||Math.abs(e.getX())>12||Math.abs(e.getZ())>12||e.getY()<55||e.getY()>90){row.add(JsonNull.INSTANCE);continue;}
    world.broken=new ArrayList<>();world.events=new ArrayList<>();world.bubbles=new JsonArray();world.mushrooms=new JsonArray();world.particles=0;
    draws=new JsonArray();splash=JsonNull.INSTANCE;bounced=false;fell=null;random.set(e,tape());
    var o=new JsonObject();o.add("before",state(e));e.setOldPosAndRot();
    // It moves this tick and neither merges nor looks for others.
    if(e instanceof Item)e.tickCount=43-(e.getId()+3)%4;else e.tickCount=3;
    world.time=chance.nextLong();e.tick();
    if(e instanceof Orb){o.addProperty("uuid",Long.toString(e.getUUID().getLeastSignificantBits()));o.addProperty("time",Long.toString(world.time));var f=(Player)following.get(e);o.add("target",f==null?JsonNull.INSTANCE:MinecartOracle.vec(new Vec3(f.getX(),f.getY()+f.getEyeHeight()/2.0,f.getZ())));}
    o.add("after",state(e));o.add("draws",draws);o.add("splash",splash);o.addProperty("bounced",bounced);o.addProperty("fell",fell);
    o.add("bubbles",world.bubbles);o.add("mushrooms",world.mushrooms);
    // Powder snow a burning one melts.
    var broken=new JsonArray();for(var p:world.broken)broken.add(MinecartOracle.cell(p));o.add("broken",broken);
    row.add(o);count++;
   }
   steps.add(row);
  }
  scene.add("steps",steps);scenes.add(scene);
 }
 static BlockState column(boolean drag){return Blocks.BUBBLE_COLUMN.defaultBlockState().setValue(BubbleColumnBlock.DRAG_DOWN,drag);}
 static List<Start> each(double x,double y,double z,double vx,double vy,double vz){return KINDS.stream().map(k->at(k,x,y,z,vx,vy,vz)).toList();}
 public static void main(String[] args)throws Exception{
  MiningToolOracle.initialize();BoatOracle.tags(BuiltInRegistries.FLUID);BoatOracle.tags(BuiltInRegistries.ENTITY_TYPE);BoatOracle.tags(BuiltInRegistries.BLOCK);
  spared=BoatOracle.field(Entity.class,"permanentlyInvulnerable");stuck=BoatOracle.field(Entity.class,"stuckSpeedMultiplier");first=BoatOracle.field(Entity.class,"firstTick");random=BoatOracle.field(Entity.class,"random");
  following=BoatOracle.field(ExperienceOrb.class,"followingPlayer");cancel=BoatOracle.field(FallingBlockEntity.class,"cancelDrop");state=BoatOracle.field(FallingBlockEntity.class,"blockState");
  var u=(sun.misc.Unsafe)BoatOracle.field(sun.misc.Unsafe.class,"theUnsafe").get(null);
  world=(World)u.allocateInstance(World.class);world.border=new WorldBorder();
  world.server=(BoatOracle.Server)u.allocateInstance(BoatOracle.Server.class);world.server.subscribers=new net.minecraft.util.debug.ServerDebugSubscribers(world.server);
  world.sources=new DamageSources(new RegistryAccess.ImmutableRegistryAccess(List.of(BoatOracle.damageTypes())).freeze());world.rules=new GameRules(FeatureFlags.DEFAULT_FLAGS);
  world.chunk=(BoatOracle.Chunk)u.allocateInstance(BoatOracle.Chunk.class);world.chunk.sections=new LevelChunkSection[]{(BoatOracle.Section)u.allocateInstance(BoatOracle.Section.class)};
  BoatOracle.field(net.minecraft.world.level.Level.class,"random").set(world,RandomSource.create(0));
  BoatOracle.field(ServerLevel.class,"players").set(world,new ArrayList<>());
  player=(Player)u.allocateInstance(OrbOracle.Target.class);
  BoatOracle.field(Entity.class,"position").set(player,new Vec3(4.5,64,.5));BoatOracle.field(Entity.class,"eyeHeight").setFloat(player,1.62f);
  var stone=Blocks.STONE.defaultBlockState();
  // On and over every kind of ground, against a wall and under a ceiling.
  for(var ground:List.of(Blocks.STONE,Blocks.ICE,Blocks.SLIME_BLOCK,Blocks.SOUL_SAND,Blocks.HONEY_BLOCK,Blocks.OAK_SLAB,Blocks.SHELF_MUSHROOM,Blocks.POWDER_SNOW,Blocks.COBWEB))for(int layout=0;layout<3;layout++){
   var m=BoatOracle.floor(ground.defaultBlockState());for(int x=-8;x<=8;x++)for(int z=-8;z<=8;z++)m.put(new BlockPos(x,62,z),stone);
   if(layout==1)for(int z=-8;z<=8;z++)for(int y=64;y<=67;y++)m.put(new BlockPos(2,y,z),stone);
   if(layout==2)for(int x=-8;x<=8;x++)for(int z=-8;z<=8;z++)m.put(new BlockPos(x,66,z),stone);
   var starts=new ArrayList<Start>();
   for(var v:List.of(Vec3.ZERO,new Vec3(.3,.2,-.1),new Vec3(.6,-.8,.4)))for(double y:new double[]{64,65.02}){starts.addAll(each(.5,y,.5,v.x,v.y,v.z));}
   for(var k:KINDS)starts.add(new Start(k,new Vec3(.25,64.5,-.75),new Vec3(.05,.02,.01),true));
   if(layout==0)starts.addAll(each(-.5,83,.5,.01,0,0));
   run("ground "+ground.getDescriptionId()+" "+layout,m,40,false,starts);run("followed "+ground.getDescriptionId()+" "+layout,m,30,true,List.of(at("orb",.5,64,.5,0,0,0),at("orb",.5,65.02,.5,.3,.2,-.1)));
  }
  // Up and down bubble columns, from their foot, their top and beside them.
  for(boolean drag:new boolean[]{true,false})for(int height:new int[]{1,2,5}){
   var m=BoatOracle.floor(stone);for(int x=-4;x<=4;x++)for(int z=-4;z<=4;z++)for(int y=64;y<64+height;y++)m.put(new BlockPos(x,y,z),x==0&&z==0?column(drag):Blocks.WATER.defaultBlockState());
   var starts=new ArrayList<Start>();for(double y:new double[]{64,64+height-.3,68+height})starts.addAll(each(.5,y,.5,0,0,0));starts.addAll(each(1.2,64+height,.6,-.1,-.05,0));
   run("column "+drag+height,m,70,false,starts);
  }
  // Down the side of a honey wall, and through a web.
  for(var side:List.of(Blocks.HONEY_BLOCK,Blocks.COBWEB)){
   var m=BoatOracle.floor(stone);for(int y=64;y<76;y++)m.put(new BlockPos(1,y,0),side.defaultBlockState());
   var starts=new ArrayList<Start>();for(double x:new double[]{.45,.52,.76,.88})starts.addAll(each(x,75,.5,.02,-.1,0));
   run("side "+side.getDescriptionId(),m,60,false,starts);
  }
  // In blocks, with a way out on each side or none.
  for(int open=0;open<12;open++){
   var m=BoatOracle.floor(stone);for(int x=-2;x<=2;x++)for(int z=-2;z<=2;z++)for(int y=64;y<=67;y++)m.put(new BlockPos(x,y,z),stone);
   var ways=List.of(new BlockPos(0,65,-1),new BlockPos(0,65,1),new BlockPos(-1,65,0),new BlockPos(1,65,0),new BlockPos(0,66,0));
   for(int i=0;i<5;i++)if(open==i||open>5&&open-6!=i)m.put(ways.get(i),i%2==0?Blocks.AIR.defaultBlockState():Blocks.OAK_SLAB.defaultBlockState());
   var starts=new ArrayList<Start>();for(double x:new double[]{.5,.2,.9})for(double z:new double[]{.5,.15,.8}){starts.add(at("item",x,65.1,z,.1,0,-.05));starts.add(at("orb",x,65.3,z,0,.02,.05));}
   run("inside "+open,m,40,false,starts);run("inside followed "+open,m,20,true,List.of(at("orb",.5,65.3,.5,0,.02,.05)));
  }
  // A stream carries them.
  for(var fluid:List.of(Blocks.WATER,Blocks.LAVA)){
   var m=BoatOracle.floor(stone);for(int x=-6;x<=1;x++)for(int z=-1;z<=1;z++)m.put(new BlockPos(x,64,z),z!=0?stone:fluid.defaultBlockState().setValue(LiquidBlock.LEVEL,Math.min(7,x+6)));
   var starts=new ArrayList<Start>();for(double x:new double[]{-5.5,-3.2})for(double y:new double[]{64,64.9,68})starts.addAll(each(x,y,.5,0,0,0));
   run("stream "+fluid.getDescriptionId(),m,60,false,starts);
  }
  var blocks=new BlockState[]{stone,stone,stone,Blocks.OAK_SLAB.defaultBlockState(),Blocks.ICE.defaultBlockState(),Blocks.SLIME_BLOCK.defaultBlockState(),Blocks.HONEY_BLOCK.defaultBlockState(),Blocks.SOUL_SAND.defaultBlockState(),Blocks.SHELF_MUSHROOM.defaultBlockState(),
   Blocks.COBWEB.defaultBlockState(),Blocks.COBWEB.defaultBlockState(),Blocks.SWEET_BERRY_BUSH.defaultBlockState(),Blocks.POWDER_SNOW.defaultBlockState(),MinecartOracle.water(0),MinecartOracle.water(2),MinecartOracle.water(5),MinecartOracle.water(8),Blocks.LAVA.defaultBlockState(),
   column(true),column(true),column(false),column(false),Blocks.LADDER.defaultBlockState(),Blocks.OAK_FENCE.defaultBlockState(),Blocks.LILY_PAD.defaultBlockState()};
  for(int s=0;s<160;s++){
   var m=BoatOracle.floor(chance.nextInt(3)==0?blocks[chance.nextInt(9)]:stone);int density=1+chance.nextInt(12);
   for(int x=-7;x<=7;x++)for(int z=-7;z<=7;z++)for(int y=64;y<=68;y++)if(chance.nextInt(24)<density)m.put(new BlockPos(x,y,z),blocks[chance.nextInt(blocks.length)]);
   var starts=new ArrayList<Start>();
   for(int i=0;i<8;i++)starts.add(new Start(KINDS.get(chance.nextInt(4)),new Vec3(chance.nextInt(12)-5.5+chance.nextDouble()*.4,64+chance.nextInt(chance.nextInt(8)==0?20:7)+chance.nextInt(3)*.4,chance.nextInt(12)-5.5+chance.nextDouble()*.4),
     new Vec3(chance.nextDouble()-.5,chance.nextDouble()*.4-.2,chance.nextDouble()-.5),chance.nextInt(12)==0));
   run("random "+s,m,40,chance.nextInt(5)==0,starts);
  }
  var out=new JsonObject();out.addProperty("version",Pin.VERSION);out.addProperty("server_sha1",Pin.SERVER_SHA1);
  out.add("scenes",scenes);Files.writeString(Path.of(args[0]),new Gson().toJson(out));
  System.out.println("PASS: "+count+" actual ticks of items, orbs, primed TNT and falling blocks in "+scenes.size()+" scenes.");
 }
}
