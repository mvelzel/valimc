import com.google.gson.*;
import java.lang.reflect.*;
import java.nio.file.*;
import java.util.*;
import java.util.function.Predicate;
import net.minecraft.core.*;
import com.mojang.serialization.Lifecycle;
import net.minecraft.core.registries.*;
import net.minecraft.resources.ResourceKey;
import net.minecraft.world.flag.FeatureFlags;
import net.minecraft.world.item.Item;
import net.minecraft.world.level.gamerules.GameRules;
import net.minecraft.network.syncher.SynchedEntityData;
import net.minecraft.server.level.ServerLevel;
import net.minecraft.server.packs.*;
import net.minecraft.server.packs.repository.ServerPacksSource;
import net.minecraft.server.packs.resources.MultiPackResourceManager;
import net.minecraft.sounds.*;
import net.minecraft.tags.*;
import net.minecraft.world.damagesource.*;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.vehicle.VehicleEntity;
import net.minecraft.world.entity.vehicle.boat.*;
import net.minecraft.world.item.Items;
import net.minecraft.world.level.*;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.border.WorldBorder;
import net.minecraft.world.level.chunk.*;
import net.minecraft.world.level.chunk.status.ChunkStatus;
import net.minecraft.world.level.gameevent.GameEvent;
import net.minecraft.world.level.material.*;
import net.minecraft.world.level.storage.*;
import net.minecraft.world.phys.*;
import net.minecraft.world.scores.PlayerTeam;

/**
 * Actual AbstractBoat.tick (VMC-046a1) over supplied scenes: still, shallow,
 * flowing and falling water, under water, falls into water and onto land,
 * ground frictions, bubble columns, honey, cobwebs, lily pads, walls, boats and other entities that touch each other, and boats on leads (VMC-097b). Every tick's
 * state before and after is written; nobody rides.
 * Usage: BoatOracle OUT.json
 */
public class BoatOracle {
 static class Section extends LevelChunkSection {
  Section(){super((PalettedContainerFactory)null);}
  public boolean hasFluid(){return true;}
 }
 static class Chunk extends LevelChunk {
  LevelChunkSection[] sections;
  Chunk(){super((Level)null,(ChunkPos)null);}
  public LevelChunkSection[] getSections(){return sections;}
  public int getSectionIndexFromSectionY(int y){return 0;}
 }
 static class Server extends net.minecraft.server.dedicated.DedicatedServer {
  net.minecraft.util.debug.ServerDebugSubscribers subscribers;
  Server(){super(null,null,null,null,Optional.empty(),null,null,null,null,null);}
  public net.minecraft.util.debug.ServerDebugSubscribers debugSubscribers(){return subscribers;}
 }
 static class World extends ServerLevel {
  Server server; DamageSources sources; GameRules rules;
  public net.minecraft.server.MinecraftServer getServer(){return server;}
  public DamageSources damageSources(){return sources;}
  public GameRules getGameRules(){return rules;}
  public boolean isRainingAt(BlockPos p){return false;}
  Map<BlockPos,BlockState> blocks; Chunk chunk; WorldBorder border; List<Entity> entities; List<Integer> events; List<BlockPos> broken; List<String> heard; int ids;
  World(){super(null,null,null,null,null,null, List.of(),false);}
  public int getNextEntityId(){return ++ids;}
  public Entity getEntity(int id){return null;}
  public int getMinY(){return -64;}
  public int getMaxY(){return 319;}
  public BlockState getBlockState(BlockPos p){return blocks.getOrDefault(p,Blocks.AIR.defaultBlockState());}
  public FluidState getFluidState(BlockPos p){return getBlockState(p).getFluidState();}
  public net.minecraft.world.level.block.entity.BlockEntity getBlockEntity(BlockPos p){return null;}
  public ChunkAccess getChunk(int x,int z,ChunkStatus s,boolean load){return chunk;}
  public BlockGetter getChunkForCollisions(int x,int z){return this;}
  public WorldBorder getWorldBorder(){return border;}
  public List<Entity> getEntities(Entity e,AABB box,Predicate<? super Entity> p){
   var out=new ArrayList<Entity>();for(var o:entities)if(o!=e&&o.getBoundingBox().intersects(box)&&p.test(o))out.add(o);return out;}
  public void gameEvent(Holder<GameEvent> event,Vec3 at,GameEvent.Context c){}
  public void broadcastEntityEvent(Entity e,byte id){events.add((int)id);}
  public void playSound(Entity e,double x,double y,double z,SoundEvent s,SoundSource source,float volume,float pitch){
   if(s==SoundEvents.GENERIC_EXTINGUISH_FIRE)heard.add("hiss");if(s==SoundEvents.GENERIC_BURN)heard.add("sizzle");}
  public boolean destroyBlock(BlockPos p,boolean drops,Entity by,int limit){broken.add(p);blocks.remove(p);return true;}
 }
 static class Probe extends Boat {
  Probe(World w){super(EntityTypes.OAK_BOAT,w,()->Items.OAK_BOAT);}
  boolean destroyed;
  public PlayerTeam getTeam(){return null;}
  public void playSound(SoundEvent s,float volume,float pitch){}
  public void destroy(ServerLevel w,Item drop){destroyed=true;setRemoved(RemovalReason.KILLED);}
  public void remove(RemovalReason reason){destroyed=true;setRemoved(reason);}
  boolean snapped;
  public void dropLeash(){snapped=true;setLeashData(null);}
 }
 /** Who holds a lead, out of every boat's way. */
 static class Leader extends Other {
  boolean quad;
  Leader(World w){super(w);}
  public boolean supportQuadLeashAsHolder(){return quad;}
 }
 static class Raft extends net.minecraft.world.entity.vehicle.boat.Raft {
  Raft(World w){super(EntityTypes.BAMBOO_RAFT,w,()->Items.BAMBOO_RAFT);}
  public PlayerTeam getTeam(){return null;}
 }
 static class Other extends Entity {
  Other(World w){super(EntityTypes.COW,w);}
  protected void defineSynchedData(SynchedEntityData.Builder b){}
  protected void readAdditionalSaveData(ValueInput in){}
  protected void addAdditionalSaveData(ValueOutput out){}
  public boolean hurtServer(ServerLevel w,DamageSource s,float a){return false;}
  public boolean isPushable(){return true;}
  public PlayerTeam getTeam(){return null;}
 }
 static Field field(Class<?> c,String n)throws Exception{var f=c.getDeclaredField(n);f.setAccessible(true);return f;}
 /** Whether water has a hold on its next fall: a falling block never looks at the fluids, so what it met on its way stays. */
 static boolean wet(Entity e)throws Exception{
  if(!(e instanceof net.minecraft.world.entity.item.FallingBlockEntity))return e.isInWater();
  for(var tracker:(List<?>)field(EntityFluidInteraction.class,"fluidTrackers").get(field(Entity.class,"fluidInteraction").get(e)))
   if(((Holder<?>)field(tracker.getClass(),"fluidType").get(tracker)).value()==Fluids.WATER)return field(tracker.getClass(),"touchedWhileMoving").getBoolean(tracker);
  return false;
 }
 static JsonArray vec(Vec3 v){var a=new JsonArray();a.add(v.x);a.add(v.y);a.add(v.z);return a;}
 static <T> void tags(Registry<T> registry)throws Exception{
  try(var resources=new MultiPackResourceManager(PackType.SERVER_DATA,List.of(ServerPacksSource.createVanillaPackSource().fullResources()))){
   var tags=TagLoader.loadTagsForRegistry(resources,registry.key(),(id,required)->registry.get(id));
   var memberships=new HashMap<Holder<T>,List<TagKey<T>>>();
   tags.forEach((tag,holders)->holders.forEach(h->memberships.computeIfAbsent(h,k->new ArrayList<>()).add(tag)));
   var bind=Holder.Reference.class.getDeclaredMethod("bindTags",Collection.class);bind.setAccessible(true);
   for(var value:registry){var h=registry.wrapAsHolder(value);bind.invoke(h,memberships.getOrDefault(h,List.of()));}
  }
 }
 static MappedRegistry<DamageType> damageTypes()throws Exception{
  var original=net.minecraft.data.registries.VanillaRegistries.createWorldLookup().lookupOrThrow(Registries.DAMAGE_TYPE);
  var damage=new MappedRegistry<DamageType>(Registries.DAMAGE_TYPE,Lifecycle.stable());
  for(var key:original.listElementIds().toList())damage.register(key,original.getOrThrow(key).value(),RegistrationInfo.BUILT_IN);
  damage.freeze();tags(damage);return damage;
 }
 static Method bubbles;static Field status,sunk,spin,friction,lastYd,above,drag,stuck;
 static JsonObject state(AbstractBoat b)throws Exception{
  var o=new JsonObject();o.add("position",vec(b.position()));o.add("velocity",vec(b.getDeltaMovement()));
  o.addProperty("on_ground",b.onGround());o.addProperty("no_gravity",b.isNoGravity());
  var s=status.get(b);o.addProperty("status",s==null?null:s.toString().toLowerCase(Locale.ROOT));
  o.addProperty("sunk",(int)sunk.getFloat(b));o.addProperty("spin",(double)spin.getFloat(b));
  o.addProperty("land_friction",(double)friction.getFloat(b));o.addProperty("last_yd",lastYd.getDouble(b));
  o.addProperty("bubble_time",(int)bubbles.invoke(b));o.addProperty("above_bubbles",above.getBoolean(b));o.addProperty("bubbles_drag",drag.getBoolean(b));
  o.addProperty("hurt",b.getHurtTime());o.addProperty("hurt_dir",b.getHurtDir());o.addProperty("damage",(double)b.getDamage());o.addProperty("fire_ticks",b.getRemainingFireTicks());
  o.addProperty("destroyed",b instanceof Probe p&&p.destroyed);
  o.add("stuck",vec((Vec3)stuck.get(b)));o.addProperty("fall",b.fallDistance);o.addProperty("wet",wet(b));o.addProperty("quiet",Math.max(BoatOracle.field(Entity.class,"extinguishSoundCooldown").getInt(b),0));
  o.addProperty("yaw",(double)b.getYRot());if(b.getLeashData()!=null)o.addProperty("momentum",b.getLeashData().angularMomentum);
  if(b instanceof Probe p)o.addProperty("snapped",p.snapped);
  return o;
 }
 record Start(Vec3 position,Vec3 velocity,boolean noGravity){}
 static Start at(double x,double y,double z){return new Start(new Vec3(x,y,z),Vec3.ZERO,false);}
 static Start at(double x,double y,double z,double vx,double vy,double vz){return new Start(new Vec3(x,y,z),new Vec3(vx,vy,vz),false);}
 static JsonArray scenes=new JsonArray();static World world;static int count=0;
 static void fill(Map<BlockPos,BlockState> m,int x0,int y0,int z0,int x1,int y1,int z1,BlockState s){
  for(int x=x0;x<=x1;x++)for(int y=y0;y<=y1;y++)for(int z=z0;z<=z1;z++)m.put(new BlockPos(x,y,z),s);
 }
 /** Who leads the first boat of a scene, and where it goes. */
 static java.util.function.IntFunction<Vec3> way;static boolean quad;
 static void led(String name,Map<BlockPos,BlockState> blocks,int ticks,boolean four,java.util.function.IntFunction<Vec3> path,Start... starts)throws Exception{
  way=path;quad=four;run(name,blocks,ticks,starts);way=null;
 }
 static JsonObject end(Entity e){var o=new JsonObject();o.add("position",vec(e.position()));o.addProperty("width",(double)e.getBbWidth());o.addProperty("height",(double)e.getBbHeight());o.addProperty("yaw",(double)e.getYRot());o.add("movement",vec(e.getKnownMovement()));o.addProperty("quad",e.supportQuadLeashAsHolder());return o;}
 static void run(String name,Map<BlockPos,BlockState> blocks,int ticks,Start... starts)throws Exception{run(name,blocks,ticks,List.of(),starts);}
 static void run(String name,Map<BlockPos,BlockState> blocks,int ticks,List<Vec3> others,Start... starts)throws Exception{
  world.blocks=new HashMap<>(blocks);world.entities=new ArrayList<>();world.ids=0;
  var scene=new JsonObject();scene.addProperty("name",name);
  var cells=new JsonArray();blocks.forEach((p,s)->{var c=new JsonArray();c.add(p.getX());c.add(p.getY());c.add(p.getZ());c.add(Block.getId(s));cells.add(c);});scene.add("blocks",cells);
  var boats=new ArrayList<AbstractBoat>();
  for(var s:starts){AbstractBoat b=name.startsWith("raft")?new Raft(world):new Probe(world);b.setInitialPos(s.position.x,s.position.y,s.position.z);b.setDeltaMovement(s.velocity);b.setNoGravity(s.noGravity);boats.add(b);world.entities.add(b);}
  var peers=new ArrayList<Other>();for(var p:others){var o=new Other(world);o.setPos(p.x,p.y,p.z);peers.add(o);world.entities.add(o);}
  var near=new JsonArray();for(var p:peers){var o=new JsonObject();o.add("position",vec(p.position()));var bb=p.getBoundingBox();var box=new JsonArray();for(double d:new double[]{bb.minX,bb.minY,bb.minZ,bb.maxX,bb.maxY,bb.maxZ})box.add(d);o.add("box",box);near.add(o);}scene.add("near",near);
  var steps=new JsonArray();
  Leader leader=null;if(way!=null){leader=new Leader(world);leader.quad=quad;leader.setPos(way.apply(0).x,way.apply(0).y,way.apply(0).z);boats.getFirst().setYRot(37);boats.getFirst().setLeashedTo(leader,false);}
  for(int tick=0;tick<ticks;tick++){
   var row=new JsonObject();
   if(leader!=null){var to=way.apply(tick);leader.setDeltaMovement(to.subtract(leader.position()));leader.setPos(to.x,to.y,to.z);leader.setYRot(tick*7);row.add("leader",end(leader));}
   var before=new JsonArray();for(var b:boats)before.add(state(b));row.add("before",before);
   world.events=new ArrayList<>();world.heard=new ArrayList<>();world.broken=new ArrayList<>();for(var p:peers)p.setDeltaMovement(Vec3.ZERO);
   for(var b:boats)b.tick();
   boolean gone=boats.stream().anyMatch(Entity::isRemoved);
   var after=new JsonArray();for(var b:boats)after.add(state(b));row.add("after",after);
   var events=new JsonArray();world.events.forEach(events::add);row.add("events",events);row.add("heard",new Gson().toJsonTree(world.heard));
   var broken=new JsonArray();for(var p:world.broken){var c=new JsonArray();c.add(p.getX());c.add(p.getY());c.add(p.getZ());broken.add(c);}row.add("broken",broken);
   var pushed=new JsonArray();for(var p:peers)pushed.add(vec(p.getDeltaMovement()));row.add("pushed",pushed);
   steps.add(row);count+=boats.size();if(gone)break;
  }
  scene.add("steps",steps);scenes.add(scene);
 }
 static BlockState water(int level){return Blocks.WATER.defaultBlockState().setValue(LiquidBlock.LEVEL,level);}
 static Map<BlockPos,BlockState> pool(int top){var m=new LinkedHashMap<BlockPos,BlockState>();fill(m,-7,56,-7,7,56,7,Blocks.STONE.defaultBlockState());fill(m,-7,57,-7,7,top,7,water(0));return m;}
 static Map<BlockPos,BlockState> floor(BlockState s){var m=new LinkedHashMap<BlockPos,BlockState>();fill(m,-10,63,-10,10,63,10,s);return m;}
 public static void main(String[] args)throws Exception{
  MiningToolOracle.initialize();tags(BuiltInRegistries.FLUID);tags(BuiltInRegistries.ENTITY_TYPE);
  bubbles=AbstractBoat.class.getDeclaredMethod("getBubbleTime");bubbles.setAccessible(true);status=field(AbstractBoat.class,"status");sunk=field(AbstractBoat.class,"outOfControlTicks");spin=field(AbstractBoat.class,"deltaRotation");
  friction=field(AbstractBoat.class,"landFriction");lastYd=field(AbstractBoat.class,"lastYd");above=field(AbstractBoat.class,"isAboveBubbleColumn");
  drag=field(AbstractBoat.class,"bubbleColumnDirectionIsDown");stuck=field(Entity.class,"stuckSpeedMultiplier");
  var u=(sun.misc.Unsafe)field(sun.misc.Unsafe.class,"theUnsafe").get(null);
  world=(World)u.allocateInstance(World.class);world.border=new WorldBorder();
  world.server=(Server)u.allocateInstance(Server.class);world.server.subscribers=new net.minecraft.util.debug.ServerDebugSubscribers(world.server);
  world.sources=new DamageSources(new RegistryAccess.ImmutableRegistryAccess(List.of(damageTypes())).freeze());world.rules=new GameRules(FeatureFlags.DEFAULT_FLAGS);
  world.chunk=(Chunk)u.allocateInstance(Chunk.class);world.chunk.sections=new LevelChunkSection[]{(Section)u.allocateInstance(Section.class)};
  field(Level.class,"random").set(world,net.minecraft.util.RandomSource.create(0));
  field(ServerLevel.class,"players").set(world,new ArrayList<>());
  var stone=Blocks.STONE.defaultBlockState();
  for(String kind:List.of("boat","raft")){
   run(kind+" still",pool(63),60,at(.5,64.3,.5),at(4.2,63.4,.3,.2,0,.1));
   run(kind+" still settled",pool(63),40,at(.5,63.45,.5,.3,0,-.2));
  }
  run("no gravity",pool(63),30,new Start(new Vec3(.5,64.5,.5),new Vec3(.1,0,.05),true),new Start(new Vec3(4,63.2,4),Vec3.ZERO,true));
  run("deep start",pool(63),90,at(.5,59.2,.5),at(4.5,62.4,.5,0,-.4,0));
  run("fall into water",pool(63),70,at(.5,70,.5),at(4.5,90,-.2,.05,0,.02));
  var shallow=floor(stone);fill(shallow,-9,64,-9,9,64,9,water(0));run("shallow",shallow,40,at(.5,66,.5),at(4.5,64.2,.5));
  for(int along=0;along<2;along++){var flow=floor(stone);for(int i=-7;i<=7;i++)for(int j=-10;j<=10;j++)flow.put(along==0?new BlockPos(i,64,j):new BlockPos(j,64,i),water(Math.min(7,i+7)));
   run("flow "+along,flow,60,at(-4.3,64.6,.4),at(.3,64.6,-4.6));}
  var cascade=floor(stone);fill(cascade,-3,64,-3,3,72,3,water(8));cascade.put(new BlockPos(0,73,0),water(0));run("falling water",cascade,70,at(.5,68.2,.5),at(-2.1,75,1.4));
  for(var ground:List.of(Blocks.STONE,Blocks.ICE,Blocks.PACKED_ICE,Blocks.BLUE_ICE,Blocks.SLIME_BLOCK,Blocks.HONEY_BLOCK,Blocks.SOUL_SAND,Blocks.OAK_SLAB,Blocks.HAY_BLOCK,Blocks.SCAFFOLDING,Blocks.MAGMA_BLOCK)){
   run("ground "+ground.getDescriptionId(),floor(ground.defaultBlockState()),40,at(.5,64,.5,.35,0,-.21),at(-5.3,67.2,2.1,.1,0,.08),at(5.2,64.5,-5.1,-.02,.3,.01));}
  var mixed=floor(stone);fill(mixed,1,63,-10,10,63,10,Blocks.BLUE_ICE.defaultBlockState());run("mixed ground",mixed,40,at(.2,64,.5,.3,0,.02));
  var wall=floor(stone);fill(wall,3,64,-10,3,66,10,stone);run("wall",wall,30,at(.5,64,.5,.6,0,.2),at(1.1,66.5,-4,.4,-.1,0));
  var step=floor(stone);fill(step,3,64,-10,10,64,10,Blocks.OAK_SLAB.defaultBlockState());run("step",step,30,at(.5,64,.5,.6,0,.2));
  var bouncy=floor(stone);fill(bouncy,3,64,-10,3,66,10,Blocks.SLIME_BLOCK.defaultBlockState());run("slime wall",bouncy,30,at(.5,64,.5,.6,0,.2));
  for(boolean down:new boolean[]{false,true}){
   var column=pool(63);fill(column,0,57,0,0,63,0,Blocks.BUBBLE_COLUMN.defaultBlockState().setValue(BubbleColumnBlock.DRAG_DOWN,down));
   run("bubbles "+down,column,100,at(.5,63.45,.5));run("bubbles beside "+down,column,80,at(1.05,63.9,.8,-.03,0,0));run("bubbles under "+down,column,80,at(.6,58.5,.4));}
  var honey=floor(stone);fill(honey,2,64,-10,2,75,10,Blocks.HONEY_BLOCK.defaultBlockState());run("honey slide",honey,60,at(1.3,74,.5,.2,-.3,0),at(1.32,70,4.5,.05,0,.05));
  var web=floor(stone);fill(web,1,64,-2,3,65,2,Blocks.COBWEB.defaultBlockState());run("cobweb",web,30,at(-1,64,.5,.8,0,0));
  var berries=floor(stone);fill(berries,1,64,-2,3,64,2,Blocks.SWEET_BERRY_BUSH.defaultBlockState());run("berries",berries,20,at(-1,64,.5,.8,0,0));
  var snow=floor(stone);fill(snow,-2,64,-2,3,66,2,Blocks.POWDER_SNOW.defaultBlockState());run("powder snow",snow,40,at(.5,68,.5));run("powder snow, slowly",snow,40,at(.5,67.5,.5),at(.5,72.5,.5));
  // Beside its own cell: snow holds a boat, a berry bush does not.
  var ice=floor(Blocks.BLUE_ICE.defaultBlockState());fill(ice,3,64,-10,4,65,10,Blocks.POWDER_SNOW.defaultBlockState());fill(ice,-8,64,-10,-6,64,10,Blocks.SWEET_BERRY_BUSH.defaultBlockState());run("snow and berries",ice,60,at(.5,64,.5,.4,0,.05),at(-2,64,4.5,-.2,0,0));
  for(var fire:List.of(Blocks.FIRE,Blocks.SOUL_FIRE)){var m=floor(stone);m.put(new BlockPos(3,64,0),fire.defaultBlockState());run("fire "+fire.getDescriptionId(),m,60,at(.5,64,.5,.33,0,0));}
  var cactus=floor(stone);fill(cactus,3,63,-10,3,63,10,Blocks.SAND.defaultBlockState());fill(cactus,3,64,-10,3,66,10,Blocks.CACTUS.defaultBlockState());run("cactus",cactus,60,at(.5,64,.5,.3,0,0));
  var out0=pool(63);out0.put(new BlockPos(0,66,0),Blocks.FIRE.defaultBlockState());run("fire over water",out0,40,at(.5,67.5,.5));
  var lava=floor(stone);fill(lava,2,64,-9,9,65,9,Blocks.LAVA.defaultBlockState());run("lava",lava,60,at(.5,64,.5,.3,0,0));
  var pads=pool(63);fill(pads,2,64,-7,5,64,7,Blocks.LILY_PAD.defaultBlockState());run("lily pads",pads,30,at(-.5,63.5,.5,.5,0,.1));run("on lily pads",pads,30,at(3.5,66,.5,0,0,0));
  var border=floor(Blocks.BLUE_ICE.defaultBlockState());
  run("two boats",pool(63),60,at(.5,63.45,.5),at(1.6,63.45,.9),at(-.4,63.5,1.4,.1,0,0));
  run("stacked boats",border,40,at(.5,64,.5),at(.8,66,.7),at(3.2,64,.5,-.3,0,0));
  run("beside others",border,30,List.of(new Vec3(1.65,64,.6),new Vec3(-.4,64.7,.5)),at(.5,64,.5));
  run("on others",border,30,List.of(new Vec3(.9,64,.6)),at(.5,66,.5,.05,0,0));
  // Led: round and round, away until it snaps, from above, on four leads, and over ice.
  led("led round",pool(63),160,false,t->new Vec3(7*Math.cos(t*.06),64,7*Math.sin(t*.06)),at(.5,63.45,.5));
  led("led away",pool(63),18,false,t->new Vec3(4+t*.9,64+t*.02,1+t*.1),at(.5,63.45,.5));
  led("lifted",pool(63),120,false,t->new Vec3(1,Math.min(66+t*.2,75),2),at(.5,63.45,.5));
  led("lifted by four",pool(63),160,true,t->new Vec3(1+t*.02,Math.min(66+t*.2,76),2),at(.5,63.45,.5));
  led("led over ice",border,120,false,t->new Vec3(9*Math.sin(t*.05),64,8*Math.cos(t*.05)),at(.5,64,.5,.2,0,.1));
  led("led over slabs",floor(Blocks.OAK_SLAB.defaultBlockState()),120,false,t->new Vec3(8,65,8-t*.12),at(.5,64,.5),at(2.6,64,.9));
  led("out of reach",pool(63),5,false,t->new Vec3(14,64,0),at(.5,63.45,.5));
  var out=new JsonObject();out.addProperty("version",Pin.VERSION);out.addProperty("server_sha1",Pin.SERVER_SHA1);
  var sizes=new JsonObject();for(var t:List.of(EntityTypes.OAK_BOAT,EntityTypes.BAMBOO_RAFT)){var d=t.getDimensions();var a=new JsonArray();a.add((double)d.width());a.add((double)d.height());a.add((double)d.eyeHeight());sizes.add(EntityType.getKey(t).getPath(),a);}out.add("sizes",sizes);
  out.add("scenes",scenes);
  Files.writeString(Path.of(args[0]),new Gson().toJson(out));
  System.out.println("PASS: "+count+" actual AbstractBoat.tick observations in "+scenes.size()+" scenes.");
 }
}
