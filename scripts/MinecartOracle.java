import com.google.common.collect.ImmutableList;
import com.google.gson.*;
import java.lang.reflect.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.*;
import net.minecraft.core.registries.*;
import net.minecraft.network.syncher.SynchedEntityData;
import net.minecraft.server.level.*;
import net.minecraft.sounds.*;
import net.minecraft.world.damagesource.*;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.vehicle.VehicleEntity;
import net.minecraft.world.entity.vehicle.minecart.*;
import net.minecraft.world.flag.FeatureFlags;
import net.minecraft.world.item.*;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.block.state.properties.*;
import net.minecraft.world.level.border.WorldBorder;
import net.minecraft.world.level.chunk.*;
import net.minecraft.world.level.gamerules.GameRules;
import net.minecraft.world.level.storage.*;
import net.minecraft.world.phys.*;
import net.minecraft.world.scores.PlayerTeam;

/**
 * Actual AbstractMinecart.tick (VMC-046b2) over supplied scenes: plain, chest
 * furnace, hopper and TNT minecarts (VMC-046b3) on every rail shape, slopes, curves, powered and
 * activator rails, off the track, in fluids and in blocks that slow, burn or
 * bounce them, coupling with each other, meeting other entities, and with a
 * player whose keys nudge them. Rails lie as given: nothing updates them.
 * Every tick's state before and after is written.
 * Usage: MinecartOracle OUT.json
 */
public class MinecartOracle {
 static class World extends BoatOracle.World {
  World(){super();}
  static net.minecraft.world.attribute.EnvironmentAttributeSystem env=net.minecraft.world.attribute.EnvironmentAttributeSystem.builder().build();
  public net.minecraft.world.attribute.EnvironmentAttributeSystem environmentAttributes(){return env;}
  // A detector rail finds nothing: the rails lie as given.
  public <T extends Entity> List<T> getEntities(net.minecraft.world.level.entity.EntityTypeTest<Entity,T> type,AABB box,java.util.function.Predicate<? super T> p){return new ArrayList<>();}
  public void updateNeighbourForOutputSignal(BlockPos p,Block b){}
  public net.minecraft.world.flag.FeatureFlagSet enabledFeatures(){return FeatureFlags.DEFAULT_FLAGS;}
 }
 /** What a minecart did beyond its state. */
 static class Log {boolean destroyed,lit,random;JsonArray exploded;int splashes;JsonArray fell=new JsonArray();Boolean activated;}
 static final Map<Entity,Log> logs=new IdentityHashMap<>();
 static Log log(Entity e){return logs.computeIfAbsent(e,k->new Log());}
 static class Plain extends Minecart {
  Plain(World w){super(EntityTypes.MINECART,w);}
  public PlayerTeam getTeam(){return null;}
  public void playSound(SoundEvent s,float volume,float pitch){}
  protected void doWaterSplashEffect(){log(this).splashes++;}
  public boolean causeFallDamage(double d,float m,DamageSource s){log(this).fell.add(d);return super.causeFallDamage(d,m,s);}
  public void activateMinecart(ServerLevel l,int x,int y,int z,boolean on){log(this).activated=on;super.activateMinecart(l,x,y,z,on);}
  public void destroy(ServerLevel w,Item drop){log(this).destroyed=true;setRemoved(RemovalReason.KILLED);}
 }
 static class Chest extends MinecartChest {
  Chest(World w){super(EntityTypes.CHEST_MINECART,w);}
  public PlayerTeam getTeam(){return null;}
  public void playSound(SoundEvent s,float volume,float pitch){}
  protected void doWaterSplashEffect(){log(this).splashes++;}
  public boolean causeFallDamage(double d,float m,DamageSource s){log(this).fell.add(d);return super.causeFallDamage(d,m,s);}
  public void activateMinecart(ServerLevel l,int x,int y,int z,boolean on){log(this).activated=on;}
  public void destroy(ServerLevel w,DamageSource s){log(this).destroyed=true;setRemoved(RemovalReason.UNLOADED_TO_CHUNK);}
 }
 static class Furnace extends MinecartFurnace {
  Furnace(World w){super(EntityTypes.FURNACE_MINECART,w);}
  public PlayerTeam getTeam(){return null;}
  public void playSound(SoundEvent s,float volume,float pitch){}
  protected void doWaterSplashEffect(){log(this).splashes++;}
  public boolean causeFallDamage(double d,float m,DamageSource s){log(this).fell.add(d);return super.causeFallDamage(d,m,s);}
  public void activateMinecart(ServerLevel l,int x,int y,int z,boolean on){log(this).activated=on;}
  public void destroy(ServerLevel w,Item drop){log(this).destroyed=true;setRemoved(RemovalReason.KILLED);}
 }
 static class Hopper extends MinecartHopper {
  Hopper(World w){super(EntityTypes.HOPPER_MINECART,w);}
  public PlayerTeam getTeam(){return null;}
  public void playSound(SoundEvent s,float volume,float pitch){}
  protected void doWaterSplashEffect(){log(this).splashes++;}
  public boolean causeFallDamage(double d,float m,DamageSource s){log(this).fell.add(d);return super.causeFallDamage(d,m,s);}
  public void activateMinecart(ServerLevel l,int x,int y,int z,boolean on){log(this).activated=on;super.activateMinecart(l,x,y,z,on);}
  // What it takes in is HopperOracle's.
  public boolean suckInItems(){return false;}
  public void destroy(ServerLevel w,DamageSource s){log(this).destroyed=true;setRemoved(RemovalReason.UNLOADED_TO_CHUNK);}
 }
 static class Tnt extends MinecartTNT {
  Tnt(World w){super(EntityTypes.TNT_MINECART,w);}
  public PlayerTeam getTeam(){return null;}
  public void playSound(SoundEvent s,float volume,float pitch){}
  protected void doWaterSplashEffect(){log(this).splashes++;}
  public boolean causeFallDamage(double d,float m,DamageSource s){log(this).fell.add(d);return super.causeFallDamage(d,m,s);}
  public void activateMinecart(ServerLevel l,int x,int y,int z,boolean on){log(this).activated=on;super.activateMinecart(l,x,y,z,on);}
  // A tick's first explosion ends it.
  protected void explode(DamageSource s,double speed){var l=log(this);if(l.exploded!=null)return;l.exploded=new JsonArray();l.exploded.add(speed);l.exploded.add(isPrimed());setRemoved(RemovalReason.DISCARDED);}
  public void primeFuse(DamageSource s){log(this).lit=true;super.primeFuse(s);}
  public void destroy(ServerLevel w,DamageSource s){boolean unlit=!isPrimed();super.destroy(w,s);if(unlit&&isPrimed())log(this).random=true;}
  public void destroy(ServerLevel w,Item drop){log(this).destroyed=true;setRemoved(RemovalReason.KILLED);}
 }
 static class Other extends Entity {
  boolean boarded;
  Other(World w){super(EntityTypes.COW,w);}
  protected void defineSynchedData(SynchedEntityData.Builder b){}
  protected void readAdditionalSaveData(ValueInput in){}
  protected void addAdditionalSaveData(ValueOutput out){}
  public boolean hurtServer(ServerLevel w,DamageSource s,float a){return false;}
  public boolean isPushable(){return true;}
  public PlayerTeam getTeam(){return null;}
  public boolean startRiding(Entity e,boolean force,boolean trigger){boarded=true;try{passengers.set(e,ImmutableList.of(this));vehicle.set(this,e);}catch(Exception x){throw new RuntimeException(x);}return true;}
 }
 /** An armour stand, whose own tick pushes minecarts (VMC-097b). */
 static class Stand extends net.minecraft.world.entity.decoration.ArmorStand {
  Stand(World w){super(EntityTypes.ARMOR_STAND,w);}
  public PlayerTeam getTeam(){return null;}
  void shove(){pushEntities();}
 }
 static class Rider extends ServerPlayer {
  Vec3 intent;
  Rider(){super(null,null,null,null);}
  public Vec3 getLastClientMoveIntent(){return intent;}
  public boolean causeFallDamage(double d,float m,DamageSource s){return false;}
 }
 static Field passengers,vehicle,stuck,first,fuel,fuse;
 static JsonArray vec(Vec3 v){var a=new JsonArray();a.add(v.x);a.add(v.y);a.add(v.z);return a;}
 static JsonArray cell(BlockPos p){var a=new JsonArray();a.add(p.getX());a.add(p.getY());a.add(p.getZ());return a;}
 static JsonObject state(AbstractMinecart c)throws Exception{
  var o=new JsonObject();o.add("position",vec(c.position()));o.add("velocity",vec(c.getDeltaMovement()));
  o.addProperty("yaw",(double)c.getYRot());o.addProperty("flipped",c.isFlipped());
  o.addProperty("on_ground",c.onGround());o.addProperty("no_gravity",c.isNoGravity());
  o.add("stuck",vec((Vec3)stuck.get(c)));o.addProperty("fall",(double)c.fallDistance);
  o.addProperty("wet",BoatOracle.wet(c));o.addProperty("lava",c.isInLava());o.addProperty("quiet",Math.max(BoatOracle.field(Entity.class,"extinguishSoundCooldown").getInt(c),0));o.addProperty("first",first.getBoolean(c));
  o.add("push",c instanceof MinecartFurnace f?vec(f.push):JsonNull.INSTANCE);
  if(c instanceof MinecartFurnace f)o.addProperty("fuel",fuel.getInt(f));
  if(c instanceof MinecartHopper h)o.addProperty("enabled",h.isEnabled());
  if(c instanceof MinecartTNT t)o.addProperty("fuse",t.getFuse());
  o.addProperty("occupied",c.isVehicle());
  o.addProperty("hurt",c.getHurtTime());o.addProperty("hurt_dir",c.getHurtDir());o.addProperty("damage",(double)c.getDamage());o.addProperty("fire_ticks",c.getRemainingFireTicks());
  return o;
 }
 record Start(String kind,Vec3 position,Vec3 velocity,float yaw,Vec3 intent){}
 static Start at(String kind,double x,double y,double z,double vx,double vy,double vz){return new Start(kind,new Vec3(x,y,z),new Vec3(vx,vy,vz),0,null);}
 static JsonArray scenes=new JsonArray();static World world;static int count=0,railed=0;static sun.misc.Unsafe u;
 static void run(String name,Map<BlockPos,BlockState> blocks,int ticks,List<Vec3> others,Start... starts)throws Exception{
  world.blocks=new HashMap<>(blocks);world.entities=new ArrayList<>();world.ids=0;logs.clear();
  var scene=new JsonObject();scene.addProperty("name",name);
  var cells=new JsonArray();blocks.forEach((p,s)->{var c=cell(p);c.add(Block.getId(s));cells.add(c);});scene.add("blocks",cells);
  var carts=new ArrayList<AbstractMinecart>();var kinds=new JsonArray();var intents=new JsonArray();
  for(var s:starts){
   AbstractMinecart c=switch(s.kind){case "chest"->new Chest(world);case "furnace"->new Furnace(world);case "hopper"->new Hopper(world);case "tnt"->new Tnt(world);default->new Plain(world);};
   c.setInitialPos(s.position.x,s.position.y,s.position.z);c.setDeltaMovement(s.velocity);c.setYRot(s.yaw);
   var kind=new JsonObject();kind.addProperty("type",s.kind.equals("plain")?"minecart":s.kind+"_minecart");kind.add("signal",JsonNull.INSTANCE);kind.addProperty("guest",name.startsWith("guest")&&!carts.isEmpty());
   if(c instanceof Chest h){
    int fill=carts.size()*9;for(int i=0;i<fill;i++)h.setItem(i,new ItemStack(Items.STONE,64));
    if(name.endsWith("loot"))h.setLootTable(ResourceKeys.table(),1);else kind.addProperty("signal",net.minecraft.world.inventory.AbstractContainerMenu.getRedstoneSignalFromContainer(h));}
   if(c instanceof Hopper h){
    for(int i=0;i<carts.size()+1;i++)h.setItem(i,new ItemStack(Items.STONE,40));
    kind.addProperty("signal",net.minecraft.world.inventory.AbstractContainerMenu.getRedstoneSignalFromContainer(h));}
   if(c instanceof Tnt t&&name.endsWith("lit"))fuse.setInt(t,25);
   if(c instanceof Furnace f){fuel.setInt(f,20+carts.size()*17);f.push=new Vec3(s.velocity.x*3,0,s.velocity.z*3+.05);}
   if(s.intent!=null){var r=(Rider)u.allocateInstance(Rider.class);r.intent=s.intent;r.setId(world.getNextEntityId());passengers.set(r,ImmutableList.of());passengers.set(c,ImmutableList.of(r));}
   intents.add(s.intent==null?JsonNull.INSTANCE:vec(s.intent));kinds.add(kind);carts.add(c);world.entities.add(c);}
  scene.add("kinds",kinds);scene.add("intents",intents);
  boolean stands=name.startsWith("stand");var peers=new ArrayList<Entity>();for(var p:others){var o=stands?new Stand(world):new Other(world);o.setPos(p.x,p.y,p.z);peers.add(o);world.entities.add(o);}
  var near=new JsonArray();for(var p:peers){var o=new JsonObject();o.add("position",vec(p.position()));var bb=p.getBoundingBox();var box=new JsonArray();for(double d:new double[]{bb.minX,bb.minY,bb.minZ,bb.maxX,bb.maxY,bb.maxZ})box.add(d);o.add("box",box);o.addProperty("stand",stands);near.add(o);}scene.add("near",near);
  var steps=new JsonArray();
  for(int tick=0;tick<ticks;tick++){
   var row=new JsonObject();var before=new JsonArray();for(var c:carts)before.add(state(c));row.add("before",before);
   world.events=new ArrayList<>();world.heard=new ArrayList<>();world.broken=new ArrayList<>();logs.clear();
   for(var p:peers)p.setDeltaMovement(Vec3.ZERO);
   for(var c:carts){
    // Only the first of these ticks: the others wait in their own section.
    if(name.startsWith("guest")&&c!=carts.get(0))continue;
    c.setOldPosAndRot();
    // The living entities it touches push it (LivingEntity.pushEntities).
    for(var p:peers)if(p instanceof Stand s){if(c==carts.getFirst())s.shove();}else if(p.getBoundingBox().intersects(c.getBoundingBox()))c.push(p);
    if(net.minecraft.world.level.block.BaseRailBlock.isRail(world.getBlockState(c.getCurrentBlockPosOrRailBelow())))railed++;
    c.tick();
   }
   var after=new JsonArray();var did=new JsonArray();
   for(var c:carts){after.add(state(c));var l=log(c);var o=new JsonObject();o.addProperty("destroyed",l.destroyed);o.addProperty("splashes",l.splashes);o.add("fell",l.fell);o.addProperty("activated",l.activated);o.addProperty("hit",c.horizontalCollision);
    if(c instanceof Tnt){o.addProperty("lit",l.lit);o.addProperty("random",l.random);o.add("exploded",l.exploded==null?JsonNull.INSTANCE:l.exploded);}did.add(o);}
   row.add("after",after);row.add("did",did);
   var events=new JsonArray();world.events.forEach(events::add);row.add("events",events);row.add("heard",new Gson().toJsonTree(world.heard));
   var pushed=new JsonArray();var boarded=new JsonArray();for(var p:peers){pushed.add(vec(p.getDeltaMovement()));boarded.add(p instanceof Other o&&o.boarded);}row.add("pushed",pushed);row.add("boarded",boarded);
   // Powder snow a burning one melts.
   var broken=new JsonArray();for(var p:world.broken)broken.add(cell(p));row.add("broken",broken);
   steps.add(row);count+=carts.size();
   if(carts.stream().anyMatch(Entity::isRemoved)||peers.stream().anyMatch(p->p instanceof Other o&&o.boarded))break;
   if(carts.stream().anyMatch(c->Math.abs(c.getX())>13||Math.abs(c.getZ())>13||c.getY()<53||c.getY()>92))break;
  }
  scene.add("steps",steps);scenes.add(scene);
 }
 static class ResourceKeys {static net.minecraft.resources.ResourceKey<net.minecraft.world.level.storage.loot.LootTable> table(){return net.minecraft.world.level.storage.loot.BuiltInLootTables.ABANDONED_MINESHAFT;}}
 static BlockState rail(Block b,RailShape s,boolean on){
  if(b==Blocks.RAIL)return b.defaultBlockState().setValue(RailBlock.SHAPE,s);
  return b.defaultBlockState().setValue(BlockStateProperties.RAIL_SHAPE_STRAIGHT,s).setValue(BlockStateProperties.POWERED,on);
 }
 static final RailShape[] SHAPES=RailShape.values();
 static BlockState water(int level){return Blocks.WATER.defaultBlockState().setValue(LiquidBlock.LEVEL,level);}
 static Map<BlockPos,BlockState> floor(BlockState s){return BoatOracle.floor(s);}
 static void line(Map<BlockPos,BlockState> m,Block b,boolean on,int x0,int x1,int y,int z){for(int x=x0;x<=x1;x++)m.put(new BlockPos(x,y,z),rail(b,RailShape.EAST_WEST,on));}
 /** A loop of track: straight sides, four curves, and a hill on one side. */
 static Map<BlockPos,BlockState> loop(Block straight,boolean on){
  var m=floor(Blocks.STONE.defaultBlockState());
  for(int x=-5;x<=5;x++){m.put(new BlockPos(x,64,-6),rail(straight,RailShape.EAST_WEST,on));m.put(new BlockPos(x,64,6),rail(Blocks.RAIL,RailShape.EAST_WEST,false));}
  for(int z=-5;z<=5;z++){m.put(new BlockPos(-6,64,z),rail(Blocks.RAIL,RailShape.NORTH_SOUTH,false));m.put(new BlockPos(6,64,z),rail(Blocks.RAIL,RailShape.NORTH_SOUTH,false));}
  m.put(new BlockPos(-6,64,-6),rail(Blocks.RAIL,RailShape.SOUTH_EAST,false));m.put(new BlockPos(6,64,-6),rail(Blocks.RAIL,RailShape.SOUTH_WEST,false));
  m.put(new BlockPos(6,64,6),rail(Blocks.RAIL,RailShape.NORTH_WEST,false));m.put(new BlockPos(-6,64,6),rail(Blocks.RAIL,RailShape.NORTH_EAST,false));
  var stone=Blocks.STONE.defaultBlockState();
  m.put(new BlockPos(-2,64,6),rail(Blocks.RAIL,RailShape.ASCENDING_EAST,false));
  for(int x=-1;x<=1;x++){m.put(new BlockPos(x,64,6),stone);m.put(new BlockPos(x,65,6),rail(Blocks.RAIL,RailShape.EAST_WEST,false));}
  m.put(new BlockPos(2,64,6),rail(Blocks.RAIL,RailShape.ASCENDING_WEST,false));
  return m;
 }
 public static void main(String[] args)throws Exception{
  MiningToolOracle.initialize();BoatOracle.tags(BuiltInRegistries.FLUID);BoatOracle.tags(BuiltInRegistries.ENTITY_TYPE);
  passengers=BoatOracle.field(Entity.class,"passengers");vehicle=BoatOracle.field(Entity.class,"vehicle");stuck=BoatOracle.field(Entity.class,"stuckSpeedMultiplier");
  first=BoatOracle.field(Entity.class,"firstTick");fuel=BoatOracle.field(MinecartFurnace.class,"fuel");fuse=BoatOracle.field(MinecartTNT.class,"fuse");
  u=(sun.misc.Unsafe)BoatOracle.field(sun.misc.Unsafe.class,"theUnsafe").get(null);
  world=(World)u.allocateInstance(World.class);world.border=new WorldBorder();
  world.server=(BoatOracle.Server)u.allocateInstance(BoatOracle.Server.class);world.server.subscribers=new net.minecraft.util.debug.ServerDebugSubscribers(world.server);
  world.sources=new DamageSources(new RegistryAccess.ImmutableRegistryAccess(List.of(BoatOracle.damageTypes())).freeze());world.rules=new GameRules(FeatureFlags.DEFAULT_FLAGS);
  world.chunk=(BoatOracle.Chunk)u.allocateInstance(BoatOracle.Chunk.class);world.chunk.sections=new LevelChunkSection[]{(BoatOracle.Section)u.allocateInstance(BoatOracle.Section.class)};
  BoatOracle.field(net.minecraft.world.level.Level.class,"random").set(world,net.minecraft.util.RandomSource.create(0));
  BoatOracle.field(ServerLevel.class,"players").set(world,new ArrayList<>());
  var stone=Blocks.STONE.defaultBlockState();
  for(String kind:List.of("plain","chest","furnace","hopper","tnt")){
   run(kind+" loop",loop(Blocks.RAIL,false),200,List.of(),at(kind,.5,64.0625,-5.5,.4,0,0));
   run(kind+" powered loop",loop(Blocks.POWERED_RAIL,true),300,List.of(),at(kind,.5,64.0625,-5.5,.1,0,0));
   run(kind+" halted",loop(Blocks.POWERED_RAIL,false),80,List.of(),at(kind,-4.5,64.0625,-5.5,.4,0,0));
   for(var ground:List.of(Blocks.STONE,Blocks.ICE,Blocks.SLIME_BLOCK,Blocks.SOUL_SAND,Blocks.HONEY_BLOCK,Blocks.OAK_SLAB,Blocks.MAGMA_BLOCK))
    run(kind+" ground "+ground.getDescriptionId(),floor(ground.defaultBlockState()),40,List.of(),at(kind,.5,64,.5,.35,0,-.21),at(kind,-5.3,69.2,2.1,.1,0,.08));
   run(kind+" pool",BoatOracle.pool(63),60,List.of(),at(kind,.5,66,.5,.2,0,.1),at(kind,4.5,60,.5,0,0,0));
  }
  for(String kind:List.of("hopper","tnt"))for(boolean on:new boolean[]{true,false}){
   run(kind+" activated",loop(Blocks.ACTIVATOR_RAIL,on),100,List.of(),at(kind,.5,64.0625,-5.5,.3,0,0));
   var m=floor(stone);line(m,Blocks.RAIL,false,-10,-1,64,0);m.put(new BlockPos(0,64,0),rail(Blocks.ACTIVATOR_RAIL,RailShape.EAST_WEST,on));line(m,Blocks.RAIL,false,1,10,64,0);
   run(kind+" passing",m,60,List.of(),at(kind,-3.5,64.0625,.5,.35,0,0),at("furnace",-5.5,64.0625,.5,.3,0,0));
   run(kind+" lit",loop(Blocks.RAIL,false),40,List.of(),at(kind,.5,64.0625,-5.5,.4,0,0));
   // Against a wall, from a height and through what burns.
   for(double v:new double[]{.09,.2,.5}){var w=floor(stone);for(int y=64;y<67;y++)for(int z=-7;z<=7;z++)w.put(new BlockPos(4,y,z),stone);
    run(kind+" wall "+v,w,30,List.of(),at(kind,2.5,64,.5,v,0,0));}
   for(double h:new double[]{2,3.5,9,20})run(kind+" drop "+h,floor(stone),50,List.of(),at(kind,.5,64+h,.5,0,0,0));
   for(var hot:List.of(Blocks.FIRE,Blocks.LAVA,Blocks.CACTUS)){var w=floor(stone);w.put(new BlockPos(1,64,0),hot.defaultBlockState());
    run(kind+" hot",w,60,List.of(),at(kind,-.5,64,.5,.2,0,0));}
  }
  run("chest loot",loop(Blocks.RAIL,false),60,List.of(),at("chest",.5,64.0625,-5.5,.4,0,0));
  for(var intent:List.of(new Vec3(1,0,0),new Vec3(-.7,0,.7),new Vec3(0,0,1)))for(boolean on:new boolean[]{true,false}){
   run("ridden",loop(Blocks.POWERED_RAIL,on),120,List.of(),new Start("plain",new Vec3(.5,64.0625,-5.5),Vec3.ZERO,0,intent));}
  run("rider at rest",loop(Blocks.RAIL,false),60,List.of(),new Start("plain",new Vec3(.5,64.0625,-5.5),new Vec3(.3,0,0),0,Vec3.ZERO));
  // A powered rail starts a minecart away from the block at its end.
  for(var shape:List.of(RailShape.EAST_WEST,RailShape.NORTH_SOUTH))for(int side=-1;side<=1;side++){
   var m=floor(stone);boolean x=shape==RailShape.EAST_WEST;for(int i=-3;i<=3;i++)m.put(new BlockPos(x?i:0,64,x?0:i),rail(Blocks.POWERED_RAIL,shape,true));
   if(side!=0)m.put(new BlockPos(x?side:0,64,x?0:side),stone);
   run("start "+shape+side,m,40,List.of(),at("plain",.5,64.0625,.5,0,0,0));}
  for(String a:List.of("plain","chest","furnace","tnt"))for(String b:List.of("plain","chest","furnace","tnt")){
   var m=floor(stone);line(m,Blocks.RAIL,false,-10,10,64,0);
   run("couple "+a+" "+b,m,60,List.of(),at(a,-2.5,64.0625,.5,.4,0,0),at(b,.5,64.0625,.5,0,0,0),at("plain",3.5,64.0625,.5,-.2,0,0));
   run("beside "+a+" "+b,floor(stone),20,List.of(),at(a,.5,64,.5,.1,0,0),at(b,.9,64,1.3,0,0,0));}
  for(String b:List.of("plain","chest","furnace"))for(double v:new double[]{0,.2}){
   var m=floor(stone);line(m,Blocks.RAIL,false,-10,10,64,0);
   run("guest "+b+v,m,30,List.of(),at("plain",-1.5,64.0625,.5,.3,0,0),at(b,.5,64.0625,.5,v,0,0));
   run("guest beside "+b+v,floor(stone),20,List.of(),at("chest",.5,64,.5,.1,0,0),at(b,.9,64,1.3,v,0,0));}
  for(double v:new double[]{0,.05,.3}){
   var m=floor(stone);line(m,Blocks.RAIL,false,-10,10,64,0);
   run("others "+v,m,40,List.of(new Vec3(2.2,64,.8),new Vec3(4.5,64,.5)),at("plain",.5,64.0625,.5,v,0,0));
   run("others chest "+v,m,40,List.of(new Vec3(1.4,64,.8),new Vec3(4.5,64,.5)),at("chest",.5,64.0625,.5,v,0,0));
   run("stand "+v,m,40,List.of(new Vec3(.8,64,.6),new Vec3(2.1,64,.4),new Vec3(4.5,64,.5)),at("plain",.5,64.0625,.5,v,0,0));
   run("stand chest "+v,m,20,List.of(new Vec3(.8,64,.6)),at("chest",.5,64.0625,.5,v,0,0));
   run("others ridden "+v,m,40,List.of(new Vec3(1.2,64,.8),new Vec3(4.5,64,.5)),new Start("plain",new Vec3(.5,64.0625,.5),new Vec3(v,0,0),0,Vec3.ZERO));}
  // Any rail anywhere, among blocks that do something to what is in them.
  var random=new Random(46);
  var rails=new Block[]{Blocks.RAIL,Blocks.POWERED_RAIL,Blocks.DETECTOR_RAIL,Blocks.ACTIVATOR_RAIL};
  var blocks=new BlockState[]{stone,stone,Blocks.OAK_SLAB.defaultBlockState(),Blocks.ICE.defaultBlockState(),Blocks.SLIME_BLOCK.defaultBlockState(),Blocks.HONEY_BLOCK.defaultBlockState(),Blocks.SOUL_SAND.defaultBlockState(),
   Blocks.COBWEB.defaultBlockState(),Blocks.SWEET_BERRY_BUSH.defaultBlockState(),Blocks.POWDER_SNOW.defaultBlockState(),water(0),water(3),water(8),Blocks.LAVA.defaultBlockState(),Blocks.FIRE.defaultBlockState(),Blocks.CACTUS.defaultBlockState(),
   Blocks.BUBBLE_COLUMN.defaultBlockState().setValue(BubbleColumnBlock.DRAG_DOWN,true),Blocks.BUBBLE_COLUMN.defaultBlockState().setValue(BubbleColumnBlock.DRAG_DOWN,false),Blocks.REDSTONE_BLOCK.defaultBlockState(),Blocks.OAK_FENCE.defaultBlockState(),Blocks.LILY_PAD.defaultBlockState()};
  for(int s=0;s<260;s++){
   var m=floor(random.nextInt(4)==0?blocks[random.nextInt(7)]:stone);int density=random.nextInt(4);
   for(int x=-7;x<=7;x++)for(int z=-7;z<=7;z++)for(int y=64;y<=66;y++){
    int roll=random.nextInt(24);
    if(roll<(y==64?16:4)){
     var b=rails[random.nextInt(4)];var shape=SHAPES[random.nextInt(b==Blocks.RAIL?10:6)];
     m.put(new BlockPos(x,y,z),rail(b,shape,random.nextBoolean()));
    }else if(roll>=24-density)m.put(new BlockPos(x,y,z),blocks[random.nextInt(blocks.length)]);
   }
   var starts=new Start[1+random.nextInt(4)];
   for(int i=0;i<starts.length;i++){
    String kind=List.of("plain","plain","chest","furnace","hopper","tnt").get(random.nextInt(6));
    var at=new Vec3(random.nextInt(12)-5.5+random.nextDouble()*.4,64.0625+random.nextInt(6),random.nextInt(12)-5.5+random.nextDouble()*.4);
    var v=new Vec3(random.nextDouble()-.5,random.nextDouble()*.4-.2,random.nextDouble()-.5);
    var intent=kind.equals("plain")&&random.nextInt(3)==0?new Vec3(random.nextDouble()-.5,0,random.nextDouble()-.5).normalize():null;
    starts[i]=new Start(kind,at,v,random.nextFloat()*360-180,intent);
   }
   var others=new ArrayList<Vec3>();for(int i=random.nextInt(3);i>0;i--)others.add(new Vec3(random.nextDouble()*10-5,64+random.nextInt(2),random.nextDouble()*10-5));
   run("random "+s,m,60,others,starts);
  }
  var out=new JsonObject();out.addProperty("version",Pin.VERSION);out.addProperty("server_sha1",Pin.SERVER_SHA1);
  out.add("scenes",scenes);
  var types=new JsonObject();
  for(var c:List.of(new Plain(world),new Chest(world),new Furnace(world),new Hopper(world),new Tnt(world),
    new MinecartSpawner(EntityTypes.SPAWNER_MINECART,world),new MinecartCommandBlock(EntityTypes.COMMAND_BLOCK_MINECART,world))){var t=new JsonObject();t.addProperty("offset",c.getDefaultDisplayOffset());
   t.addProperty("slots",c instanceof AbstractMinecartContainer h?h.getContainerSize():0);
   var item=VehicleEntity.class.getDeclaredMethod("getDropItem");item.setAccessible(true);var drop=item.invoke(c);t.addProperty("drop",BuiltInRegistries.ITEM.getKey((Item)drop).toString());
   t.addProperty("pick",BuiltInRegistries.ITEM.getKey(c.getPickResult().getItem()).toString());t.addProperty("rideable",c.isRideable());types.add(BuiltInRegistries.ENTITY_TYPE.getKey(c.getType()).toString(),t);}
  out.add("types",types);
  Files.writeString(Path.of(args[0]),new Gson().toJson(out));
  System.out.println("PASS: "+count+" actual AbstractMinecart.tick observations ("+railed+" on rails) in "+scenes.size()+" scenes.");
 }
}
