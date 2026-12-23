import com.google.common.collect.ImmutableList;
import com.google.gson.*;
import java.lang.reflect.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.BlockPos;
import net.minecraft.core.PositionAndRotation;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.network.PacketProcessor;
import net.minecraft.network.protocol.Packet;
import net.minecraft.network.protocol.game.*;
import net.minecraft.server.level.*;
import net.minecraft.server.network.ServerGamePacketListenerImpl;
import net.minecraft.util.RandomSource;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.animal.cow.Cow;
import net.minecraft.world.entity.vehicle.boat.*;
import net.minecraft.world.entity.vehicle.minecart.Minecart;
import net.minecraft.world.item.Items;
import net.minecraft.world.level.Level;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.block.state.properties.*;
import net.minecraft.world.level.border.WorldBorder;
import net.minecraft.world.level.gamerules.GameRules;
import net.minecraft.world.flag.FeatureFlags;
import net.minecraft.world.phys.*;
import net.minecraft.world.scores.PlayerTeam;

/**
 * Riders of boats, by vanilla's own code (VMC-046a2): where a player and a
 * cow sit (`AbstractBoat.positionRider`), where a player gets off beside a
 * boat (`getDismountLocationForPassenger`) or out of one that is gone
 * (`LivingEntity.dismountVehicle`), and what `handleMoveVehicle` does with a
 * driver's moves. Minecarts sit and let off their riders the same way
 * (VMC-046b2, `AbstractMinecart.getDismountLocationForPassenger`).
 * Usage: VehicleOracle OUT.json
 */
public class VehicleOracle {
 static class Host extends BoatOracle.Server {
  PacketProcessor processor;
  public PacketProcessor packetProcessor(){return processor;}
  public boolean allowFlight(){return true;}
 }
 static class Chunks extends ServerChunkCache {
  private Chunks(){super(null,null,null,null,null,null,0,0,false,null);}
  public void move(ServerPlayer p){}
 }
 static class World extends BoatOracle.World {
  public net.minecraft.world.flag.FeatureFlagSet enabledFeatures(){return net.minecraft.world.flag.FeatureFlags.DEFAULT_FLAGS;}
  Chunks chunks;
  public ServerChunkCache getChunkSource(){return chunks;}
  public boolean hasChunksAt(int a,int b,int c,int d){return true;}
 }
 static class Rider extends ServerPlayer {
  World world; Vec3 off;
  private Rider(){super(null,null,null,null);}
  public ServerLevel level(){return world;}
  public PlayerTeam getTeam(){return null;}
  public boolean isTransmittingWaypoint(){return false;}public boolean isReceivingWaypoints(){return false;}
  public String getPlainTextName(){return "rider";}
  public boolean isShiftKeyDown(){return false;}
  public net.minecraft.world.item.ItemStack getMainHandItem(){return net.minecraft.world.item.ItemStack.EMPTY;}
  public net.minecraft.world.item.ItemStack getItemBySlot(EquipmentSlot s){return net.minecraft.world.item.ItemStack.EMPTY;}
  public boolean isBaby(){return false;}
  public Pose getPose(){return Pose.STANDING;}
  public boolean isSpectator(){return false;}
  public boolean isCreative(){return false;}
  public void resetLastActionTime(){}
  public void setKnownMovement(Vec3 v){}
  public void checkMovementStatistics(double x,double y,double z){}
  public void dismountTo(double x,double y,double z){off=new Vec3(x,y,z);}
  public void setPose(Pose p){pose=p;}
  Pose pose;
 }
 static class Beast extends Cow {
  private Beast(){super(null,null);}
  public LivingEntity getControllingPassenger(){return null;}
  public boolean isTransmittingWaypoint(){return false;}public boolean isReceivingWaypoints(){return false;}
  public PlayerTeam getTeam(){return null;}
 }
 static class Listener extends ServerGamePacketListenerImpl {
  List<Packet<?>> sent;
  private Listener(){super(null,null,null,null);}
  public void send(Packet<?> p){sent.add(p);}
  public boolean hasClientLoaded(){return true;}
  protected boolean isSingleplayerOwner(){return false;}
 }
 static class Craft extends Boat {
  Craft(World w){super(EntityTypes.OAK_BOAT,w,()->Items.OAK_BOAT);}
  public PlayerTeam getTeam(){return null;}
 }
 static class Flat extends Raft {
  Flat(World w){super(EntityTypes.BAMBOO_RAFT,w,()->Items.BAMBOO_RAFT);}
  public PlayerTeam getTeam(){return null;}
 }
 static class Chest extends ChestBoat {
  Chest(World w){super(EntityTypes.OAK_CHEST_BOAT,w,()->Items.OAK_CHEST_BOAT);}
  public PlayerTeam getTeam(){return null;}
 }
 static class FlatChest extends ChestRaft {
  FlatChest(World w){super(EntityTypes.BAMBOO_CHEST_RAFT,w,()->Items.BAMBOO_CHEST_RAFT);}
  public PlayerTeam getTeam(){return null;}
 }
 static class Cart extends Minecart {
  Cart(World w){super(EntityTypes.MINECART,w);}
  public PlayerTeam getTeam(){return null;}
 }
 static sun.misc.Unsafe unsafe;static World world;
 static void set(Object o,Class<?> c,String name,Object value)throws Exception{BoatOracle.field(c,name).set(o,value);}
 // An entity vanilla's constructor cannot make here, with what sitting reads.
 static <T extends Entity> T bare(Class<T> c,EntityType<?> type,int id,double x,double y,double z,float yaw)throws Exception{
  var e=c.cast(unsafe.allocateInstance(c));
  set(e,Entity.class,"type",type);set(e,Entity.class,"level",world);set(e,Entity.class,"dimensions",type.getDimensions());
  set(e,Entity.class,"levelCallback",net.minecraft.world.level.entity.EntityInLevelCallback.NULL);
  set(e,Entity.class,"blockPosition",BlockPos.ZERO);set(e,Entity.class,"chunkPosition",net.minecraft.world.level.ChunkPos.ZERO);set(e,Entity.class,"passengers",ImmutableList.of());
  set(e,Entity.class,"position",Vec3.ZERO);set(e,Entity.class,"deltaMovement",Vec3.ZERO);
  e.setId(id);e.setPos(x,y,z);e.setYRot(yaw);return e;
 }
 static void seat(AbstractBoat b,Entity... riders)throws Exception{
  set(b,Entity.class,"passengers",ImmutableList.copyOf(riders));for(var r:riders)set(r,Entity.class,"vehicle",b);}
 static AbstractBoat boat(String type)throws Exception{
  return switch(type){case "oak_boat"->new Craft(world);case "bamboo_raft"->new Flat(world);case "oak_chest_boat"->new Chest(world);default->new FlatChest(world);};}
 static JsonArray vec(Vec3 v){return BoatOracle.vec(v);}
 static JsonArray cells(Map<BlockPos,BlockState> m){
  var out=new JsonArray();m.forEach((p,s)->{var c=new JsonArray();c.add(p.getX());c.add(p.getY());c.add(p.getZ());c.add(Block.getId(s));out.add(c);});return out;}

 static JsonArray seats()throws Exception{
  var out=new JsonArray();
  for(String type:List.of("oak_boat","bamboo_raft","oak_chest_boat","bamboo_chest_raft"))
   for(float yaw:new float[]{0,37.5f,-90,181.25f,-179.999f})
    for(String riders:List.of("p","c","pp","pc","cc","cp")){
     if(type.contains("chest")&&riders.length()>1)continue;
     for(float spin:new float[]{0,-3.5f}){
      var b=boat(type);b.setPos(12.3,64.2,-7.7);b.setYRot(yaw);BoatOracle.spin.set(b,spin);
      var list=new Entity[riders.length()];
      for(int i=0;i<list.length;i++){
       boolean cow=riders.charAt(i)=='c';
       list[i]=cow?bare(Beast.class,EntityTypes.COW,20+i,0,0,0,11):bare(Rider.class,EntityTypes.PLAYER,20+i,0,0,0,11);
       if(list[i] instanceof Rider r)r.world=world;if(cow){list[i].setYHeadRot(140);}
      }
      seat(b,list);var row=new JsonObject();row.addProperty("type",type);row.addProperty("yaw",(double)yaw);row.addProperty("spin",(double)spin);row.add("position",vec(b.position()));
      var seated=new JsonArray();
      for(var e:list){b.positionRider(e);var s=new JsonObject();s.addProperty("cow",e instanceof Beast);s.addProperty("id",e.getId());s.add("position",vec(e.position()));
       if(e instanceof Beast){s.addProperty("yaw",(double)e.getYRot());s.addProperty("head",(double)e.getYHeadRot());}seated.add(s);}
      row.add("riders",seated);out.add(row);}}
  return out;
 }
 static Block[] ground;
 static void ground(){ground=new Block[]{Blocks.STONE,Blocks.OAK_SLAB,Blocks.OAK_FENCE,Blocks.WATER,Blocks.ICE,Blocks.OAK_STAIRS,Blocks.MOSS_CARPET,Blocks.OAK_TRAPDOOR,Blocks.LADDER,Blocks.SNOW,Blocks.HONEY_BLOCK,Blocks.CHEST};}
 static BlockState any(RandomSource r){var states=ground[r.nextInt(ground.length)].getStateDefinition().getPossibleStates();return states.get(r.nextInt(states.size()));}
 // Noise around a boat: ground of `solid` in 10, clutter above it.
 static Map<BlockPos,BlockState> clutter(RandomSource r,int height,int solid){
  var m=new LinkedHashMap<BlockPos,BlockState>();
  for(int x=-4;x<=4;x++)for(int z=-4;z<=4;z++)for(int y=61;y<=61+height;y++){
   int roll=r.nextInt(10);if(y<64){if(roll<8)m.put(new BlockPos(x,y,z),any(r));}else if(roll<solid)m.put(new BlockPos(x,y,z),any(r));}
  return m;
 }
 static Method dismount;
 static JsonArray exits()throws Exception{
  var out=new JsonArray();var r=RandomSource.create(46);
  for(int i=0;i<1500;i++){
   boolean gone=i%3==0;var m=clutter(r,5,i%5);world.blocks=new HashMap<>(m);
   var b=boat(List.of("oak_boat","bamboo_raft","oak_chest_boat").get(i%3));
   b.setPos(r.nextDouble()*2-1,63+r.nextDouble()*2,r.nextDouble()*2-1);
   float yaw=r.nextFloat()*360-180;
   var p=bare(Rider.class,EntityTypes.PLAYER,9,b.getX()+r.nextDouble()*.4-.2,b.getY()-.4,b.getZ()+r.nextDouble()*.4-.2,yaw);p.world=world;
   if(gone)set(b,Entity.class,"removalReason",Entity.RemovalReason.KILLED);
   dismount.invoke(p,b);
   var row=new JsonObject();row.add("blocks",cells(m));row.addProperty("gone",gone);row.add("vehicle",vec(b.position()));row.add("rider",vec(p.position()));
   row.addProperty("yaw",(double)yaw);row.addProperty("type",EntityType.getKey(b.getType()).getPath());row.add("off",vec(p.off));row.addProperty("pose",p.pose==null?null:p.pose.toString().toLowerCase(Locale.ROOT));out.add(row);
  }
  return out;
 }
 static void carts(JsonArray seats,JsonArray exits)throws Exception{
  var r=RandomSource.create(4602);
  for(float yaw:new float[]{0,37.5f,-90,181.25f})for(boolean cow:new boolean[]{false,true}){
   var b=new Cart(world);b.setPos(12.3,64.2,-7.7);b.setYRot(yaw);
   Entity e=cow?bare(Beast.class,EntityTypes.COW,20,0,0,0,11):bare(Rider.class,EntityTypes.PLAYER,20,0,0,0,11);if(e instanceof Rider p)p.world=world;
   set(b,Entity.class,"passengers",ImmutableList.of(e));set(e,Entity.class,"vehicle",b);b.positionRider(e);
   var row=new JsonObject();row.addProperty("type","minecart");row.addProperty("yaw",(double)yaw);row.addProperty("spin",0.0);row.add("position",vec(b.position()));
   var s=new JsonObject();s.addProperty("cow",cow);s.addProperty("id",20);s.add("position",vec(e.position()));var seated=new JsonArray();seated.add(s);row.add("riders",seated);seats.add(row);
  }
  for(int i=0;i<1500;i++){
   var m=clutter(r,5,i%8);world.blocks=new HashMap<>(m);
   var b=new Cart(world);b.setPos(r.nextDouble()*2-1,63+r.nextDouble()*2,r.nextDouble()*2-1);
   float yaw=r.nextFloat()*360-180,facing=r.nextFloat()*720-360;b.setYRot(facing);b.setFlipped(r.nextBoolean());
   var p=bare(Rider.class,EntityTypes.PLAYER,9,b.getX(),b.getY()+.1,b.getZ(),yaw);p.world=world;
   dismount.invoke(p,b);
   var row=new JsonObject();row.add("blocks",cells(m));row.addProperty("gone",false);row.add("vehicle",vec(b.position()));row.add("rider",vec(p.position()));
   row.addProperty("yaw",(double)yaw);row.addProperty("type","minecart");row.addProperty("cart_yaw",(double)facing);row.addProperty("flipped",b.isFlipped());
   row.add("off",vec(p.off));row.addProperty("pose",p.pose==null?null:p.pose.toString().toLowerCase(Locale.ROOT));exits.add(row);
  }
 }
 static JsonArray moves()throws Exception{
  var out=new JsonArray();var r=RandomSource.create(462);var c=ServerGamePacketListenerImpl.class;
  for(int i=0;i<2500;i++){
   var m=clutter(r,4,i%4);world.blocks=new HashMap<>(m);world.entities=new ArrayList<>();
   var b=new Craft(world);double y=i%2==0?64:64+r.nextDouble();b.setPos(r.nextDouble()-.5,y,r.nextDouble()-.5);b.setYRot(10);world.entities.add(b);
   b.setOnGround(r.nextBoolean());var stuck=i%17==0?new Vec3(.25,.05,.25):Vec3.ZERO;BoatOracle.stuck.set(b,stuck);
   var others=new JsonArray();
   if(i%3==0){var o=new BoatOracle.Other(world);o.setPos(b.getX()+r.nextDouble()*4-2,64,b.getZ()+r.nextDouble()*4-2);world.entities.add(o);
    var bb=o.getBoundingBox();for(double d:new double[]{bb.minX,bb.minY,bb.minZ,bb.maxX,bb.maxY,bb.maxZ})others.add(d);}
   var p=bare(Rider.class,EntityTypes.PLAYER,9,b.getX(),b.getY(),b.getZ(),0);p.world=world;seat(b,p);
   double reach=i%10==0?9:i%5==0?2:.6;var from=b.position();var first=from.add(r.nextDouble()*4-2,0,r.nextDouble()*4-2);
   var to=from.add((r.nextDouble()*2-1)*reach,i%4==0?(r.nextDouble()-.5):0,(r.nextDouble()*2-1)*reach);
   if(i%40==0)to=from.add(11,0,0);
   var l=(Listener)unsafe.allocateInstance(Listener.class);l.sent=new ArrayList<>();l.player=p;
   set(l,net.minecraft.server.network.ServerCommonPacketListenerImpl.class,"server",world.server);set(l,c,"lastVehicle",b);
   String[] axis={"X","Y","Z"};double[] f={first.x,first.y,first.z},g={from.x,from.y,from.z};
   for(int a=0;a<3;a++){set(l,c,"vehicleFirstGood"+axis[a],f[a]);set(l,c,"vehicleLastGood"+axis[a],g[a]);}
   float yaw=r.nextFloat()*800-400,pitch=r.nextFloat()*20-10;boolean ground=r.nextBoolean();
   l.handleMoveVehicle(new ServerboundMoveVehiclePacket(PositionAndRotation.of(to,yaw,pitch),ground));
   var row=new JsonObject();row.add("blocks",cells(m));row.add("others",others);row.add("position",vec(from));row.add("first",vec(first));row.add("target",vec(to));
   row.add("stuck",vec(stuck));row.addProperty("on_ground",b.onGround());
   row.addProperty("yaw",(double)yaw);row.addProperty("corrected",!l.sent.isEmpty());row.add("after",vec(b.position()));row.addProperty("after_yaw",(double)b.getYRot());
   out.add(row);
  }
  return out;
 }
 public static void main(String[] args)throws Exception{
  MiningToolOracle.initialize();ground();BoatOracle.tags(BuiltInRegistries.FLUID);BoatOracle.tags(BuiltInRegistries.ENTITY_TYPE);
  unsafe=(sun.misc.Unsafe)BoatOracle.field(sun.misc.Unsafe.class,"theUnsafe").get(null);
  BoatOracle.spin=BoatOracle.field(AbstractBoat.class,"deltaRotation");BoatOracle.stuck=BoatOracle.field(Entity.class,"stuckSpeedMultiplier");
  world=(World)unsafe.allocateInstance(World.class);world.border=new WorldBorder();world.blocks=new HashMap<>();world.entities=new ArrayList<>();world.events=new ArrayList<>();
  var host=(Host)unsafe.allocateInstance(Host.class);host.processor=new PacketProcessor(Thread.currentThread());world.server=host;
  world.rules=new GameRules(FeatureFlags.DEFAULT_FLAGS);world.chunks=(Chunks)unsafe.allocateInstance(Chunks.class);
  world.chunk=(BoatOracle.Chunk)unsafe.allocateInstance(BoatOracle.Chunk.class);world.chunk.sections=new net.minecraft.world.level.chunk.LevelChunkSection[]{(BoatOracle.Section)unsafe.allocateInstance(BoatOracle.Section.class)};
  BoatOracle.field(Level.class,"random").set(world,RandomSource.create(0));
  dismount=LivingEntity.class.getDeclaredMethod("dismountVehicle",Entity.class);dismount.setAccessible(true);
  var out=new JsonObject();out.addProperty("version","26.3");out.addProperty("server_sha1","33680f5f2ac32864d6d7cf5e56a705fdb3e05f4c");
  var seats=seats();var exits=exits();carts(seats,exits);
  out.add("seats",seats);out.add("exits",exits);out.add("moves",moves());
  Files.writeString(Path.of(args[0]),new Gson().toJson(out));
  System.out.println("PASS: "+out.getAsJsonArray("seats").size()+" seatings, "+out.getAsJsonArray("exits").size()+" dismounts and "+out.getAsJsonArray("moves").size()+" handleMoveVehicle decisions.");
 }
}
