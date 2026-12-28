import com.google.gson.*;
import java.lang.reflect.Method;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.*;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.server.level.ServerLevel;
import net.minecraft.util.RandomSource;
import net.minecraft.world.entity.Entity;
import net.minecraft.world.entity.vehicle.minecart.*;
import net.minecraft.world.flag.FeatureFlags;
import net.minecraft.world.item.ItemStack;
import net.minecraft.world.item.Items;
import net.minecraft.world.level.BaseCommandBlock;
import net.minecraft.world.level.ChunkPos;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.block.state.properties.*;
import net.minecraft.world.level.gamerules.GameRules;
import net.minecraft.world.phys.AABB;
import net.minecraft.world.phys.BlockHitResult;
import net.minecraft.world.phys.Vec3;
import net.minecraft.world.ticks.LevelChunkTicks;
import net.minecraft.world.ticks.LevelTicks;

/**
 * Rails (VMC-046b1) from the pinned version: random rail scenes over RedstoneOracle's probe level, in its
 * scene format (`check_redstone.exs` replays them). Rails of the four kinds, in any shape or as a
 * player places them, go down and up beside each other on ground of uneven height, lose their floor
 * or the block a slope leans on, and take power from levers, blocks and torches; minecarts (plain,
 * chest and command block ones, kinds 3, 16 + signal and 32 + successes) stand on detector rails,
 * which comparators read. Some scenes lay a line of powered or activator rails longer than power
 * reaches with a lever at one end, and some a detector rail in a line with a comparator beside it.
 *
 * Usage: RailOracle OUT [SCENES [SEED]]
 */
public class RailOracle {
  static final int FLOOR_Y=63,MIN_X=118,MAX_X=138,MIN_Z=-3,MAX_Z=3,TICKS=200,ACTIVE=150;
  static final List<Direction> SIDES=List.of(Direction.NORTH,Direction.EAST,Direction.SOUTH,Direction.WEST);

  static void setField(Object owner,Class<?> type,String name,Object value)throws Exception{
    var f=type.getDeclaredField(name);f.setAccessible(true);f.set(owner,value);
  }

  /** The minecarts by kind: a plain one, chest ones by their signal, command block ones by their successes. */
  static Entity[] carts(RedstoneOracle.Probe probe)throws Exception{
    var field=sun.misc.Unsafe.class.getDeclaredField("theUnsafe");field.setAccessible(true);
    var unsafe=(sun.misc.Unsafe)field.get(null);
    var out=Arrays.copyOf(probe.stubs,48);out[3]=(Entity)unsafe.allocateInstance(Minecart.class);
    for(int signal=0;signal<16;signal++){
      var chest=(MinecartChest)unsafe.allocateInstance(MinecartChest.class);
      var items=NonNullList.withSize(27,ItemStack.EMPTY);
      int count=signal==0?0:signal==1?1:(int)Math.ceil((signal-1)*27*64/14.0);
      for(int i=0;count>0;i++){int n=Math.min(64,count);items.set(i,new ItemStack(Items.STONE,n));count-=n;}
      setField(chest,Entity.class,"level",probe);setField(chest,AbstractMinecartContainer.class,"itemStacks",items);
      int read=net.minecraft.world.inventory.AbstractContainerMenu.getRedstoneSignalFromContainer(chest);
      if(read!=signal)throw new AssertionError("chest signal "+signal+" reads "+read);
      out[16+signal]=chest;
      var command=(MinecartCommandBlock)unsafe.allocateInstance(MinecartCommandBlock.class);
      for(var inner:MinecartCommandBlock.class.getDeclaredClasses())if(BaseCommandBlock.class.isAssignableFrom(inner))
        setField(command,MinecartCommandBlock.class,"commandBlock",unsafe.allocateInstance(inner));
      command.getCommandBlock().setSuccessCount(signal);out[32+signal]=command;
    }
    return out;
  }

  static BlockState rail(Random random){
    int roll=random.nextInt(10);
    var block=(BaseRailBlock)(roll<5?Blocks.RAIL:roll<7?Blocks.POWERED_RAIL:roll<8?Blocks.ACTIVATOR_RAIL:Blocks.DETECTOR_RAIL);
    var state=block.defaultBlockState();
    // As a player places it, or as `/setblock` does, in any shape.
    if(random.nextInt(4)!=0)return state.setValue(block.getShapeProperty(),random.nextBoolean()?RailShape.NORTH_SOUTH:RailShape.EAST_WEST);
    state=state.setValue(block.getShapeProperty(),RedstoneOracle.any(random,List.copyOf(block.getShapeProperty().getPossibleValues())));
    if(state.hasProperty(BlockStateProperties.POWERED))state=state.setValue(BlockStateProperties.POWERED,random.nextInt(3)==0);
    return state;
  }

  static BlockState pick(Random random){
    int roll=random.nextInt(100);
    if(roll<60)return rail(random);
    if(roll<70)return Blocks.AIR.defaultBlockState();
    if(roll<80)return Blocks.STONE.defaultBlockState();
    if(roll<83)return Blocks.GLASS.defaultBlockState();
    if(roll<86)return Blocks.OAK_SLAB.defaultBlockState().setValue(SlabBlock.TYPE,random.nextBoolean()?SlabType.TOP:SlabType.BOTTOM);
    if(roll<89)return Blocks.REDSTONE_BLOCK.defaultBlockState();
    if(roll<91)return Blocks.REDSTONE_TORCH.defaultBlockState();
    if(roll<94)return Blocks.LEVER.defaultBlockState().setValue(LeverBlock.FACE,RedstoneOracle.any(random,List.of(AttachFace.values())))
      .setValue(LeverBlock.FACING,RedstoneOracle.any(random,SIDES));
    if(roll<96)return Blocks.REDSTONE_LAMP.defaultBlockState();
    if(roll<98)return Blocks.OBSERVER.defaultBlockState().setValue(ObserverBlock.FACING,RedstoneOracle.any(random,List.of(Direction.values())));
    return Blocks.COMPARATOR.defaultBlockState().setValue(ComparatorBlock.FACING,RedstoneOracle.any(random,SIDES));
  }

  static BlockState lever(){return Blocks.LEVER.defaultBlockState().setValue(LeverBlock.FACE,AttachFace.FLOOR);}

  static int kind(Random random){int roll=random.nextInt(8);return roll<3?3:roll<6?16+random.nextInt(16):32+random.nextInt(16);}

  /** A minecart's box (0.98 by 0.7) near the middle of `pos`, until `until`. */
  static JsonArray cart(Random random,BlockPos pos,int kind,int until){
    double x=pos.getX()+0.5+(random.nextDouble()-0.5)*1.4,z=pos.getZ()+0.5+(random.nextDouble()-0.5)*1.4;
    double y=pos.getY()+RedstoneOracle.any(random,List.of(0.0625,0.5,0.9));
    return RedstoneOracle.action("entity",pos,x-0.49,y,z-0.49,x+0.49,y+0.7,z+0.49,kind,until);
  }

  /** Eleven to sixteen powered or activator rails in a row, some a step up, with a lever at one end. */
  static void line(Random random,TreeMap<Integer,List<JsonArray>> scripted){
    int z=MIN_Z+1+random.nextInt(MAX_Z-MIN_Z-2),t0=random.nextInt(20),length=11+random.nextInt(6),up=random.nextInt(3)==0?-1:3+random.nextInt(6);
    var block=random.nextInt(3)==0?Blocks.ACTIVATOR_RAIL:Blocks.POWERED_RAIL;int x=MIN_X+1;
    var rail=RedstoneOracle.id(block.defaultBlockState().setValue(PoweredRailBlock.SHAPE,RailShape.EAST_WEST));
    int y=FLOOR_Y+1;
    for(int i=0;i<length;i++){
      if(i==up)y++;
      if(y>FLOOR_Y+1)RedstoneOracle.at(scripted,t0,RedstoneOracle.action("set",new BlockPos(x+i,FLOOR_Y+1,z),RedstoneOracle.id(Blocks.STONE.defaultBlockState())));
      RedstoneOracle.at(scripted,t0+i/4,RedstoneOracle.action("set",new BlockPos(x+i,y,z),rail));
    }
    var lever=new BlockPos(x-1,FLOOR_Y+1,z);
    RedstoneOracle.at(scripted,t0+5,RedstoneOracle.action("set",lever,RedstoneOracle.id(lever())));
    for(int t=t0+7;t<ACTIVE;t+=6+random.nextInt(12))RedstoneOracle.at(scripted,t,RedstoneOracle.action("use",lever,4,1));
  }

  /** A detector rail between rails with a comparator into a lamp beside it; carts come and go. */
  static void detector(Random random,TreeMap<Integer,List<JsonArray>> scripted){
    int x=126+random.nextInt(4),t0=random.nextInt(20);var pos=new BlockPos(x,FLOOR_Y+1,-1+random.nextInt(2));
    var next=random.nextBoolean()?Blocks.POWERED_RAIL.defaultBlockState():Blocks.RAIL.defaultBlockState();
    RedstoneOracle.at(scripted,t0,RedstoneOracle.action("set",pos,RedstoneOracle.id(Blocks.DETECTOR_RAIL.defaultBlockState())));
    RedstoneOracle.at(scripted,t0,RedstoneOracle.action("set",pos.north(),RedstoneOracle.id(next)));
    RedstoneOracle.at(scripted,t0,RedstoneOracle.action("set",pos.south(),RedstoneOracle.id(next)));
    // A comparator's input is behind it, toward its facing.
    RedstoneOracle.at(scripted,t0+1,RedstoneOracle.action("set",pos.east(),
      RedstoneOracle.id(Blocks.COMPARATOR.defaultBlockState().setValue(ComparatorBlock.FACING,Direction.WEST))));
    RedstoneOracle.at(scripted,t0+1,RedstoneOracle.action("placed",pos.east()));
    RedstoneOracle.at(scripted,t0+1,RedstoneOracle.action("set",pos.east(2),RedstoneOracle.id(Blocks.REDSTONE_LAMP.defaultBlockState())));
    for(int t=t0+3;t<ACTIVE;t+=25+random.nextInt(25))RedstoneOracle.at(scripted,t,cart(random,pos,kind(random),t+1+random.nextInt(40)));
  }

  /** `entityInside` of the detector rails (and what else feels an entity) each body's box touches. */
  static void contacts(RedstoneOracle.Probe probe)throws Exception{
    for(var body:List.copyOf(probe.bodies)){
      var box=body.box().deflate(1.0E-5);var entity=probe.stubs[body.kind()];
      for(int z=floor(box.minZ);z<=floor(box.maxZ);z++)for(int y=floor(box.minY);y<=floor(box.maxY);y++)for(int x=floor(box.minX);x<=floor(box.maxX);x++){
        var pos=new BlockPos(x,y,z);var state=probe.cell(pos);
        if(state.getBlock() instanceof DetectorRailBlock)state.entityInside(probe,pos,entity,null,true);
      }
    }
  }

  static int floor(double v){return net.minecraft.util.Mth.floor(v);}

  public static void main(String[] args)throws Exception{
    var out=args[0];int sceneCount=args.length>1?Integer.parseInt(args[1]):160;
    var random=new Random(args.length>2?Long.parseLong(args[2]):46_201L);
    var lookup=MiningToolOracle.initialize();var probe=RedstoneOracle.probe(lookup);probe.stubs=carts(probe);
    Method tickBlock=ServerLevel.class.getDeclaredMethod("tickBlock",BlockPos.class,Block.class);tickBlock.setAccessible(true);
    var unsafeField=sun.misc.Unsafe.class.getDeclaredField("theUnsafe");unsafeField.setAccessible(true);
    var user=(RedstoneOracle.User)((sun.misc.Unsafe)unsafeField.get(null)).allocateInstance(RedstoneOracle.User.class);
    var abilities=new net.minecraft.world.entity.player.Abilities();abilities.mayBuild=true;
    setField(user,net.minecraft.world.entity.player.Player.class,"abilities",abilities);
    var stone=Blocks.STONE.defaultBlockState();var scenes=new JsonArray();var tally=new TreeMap<String,Integer>();
    for(int s=0;s<sceneCount;s++){
      long levelSeed=random.nextLong();RedstoneOracle.setRandom(probe,RandomSource.create(levelSeed));
      probe.time=0;probe.subTick=0;probe.bodies.clear();probe.rules=new GameRules(FeatureFlags.DEFAULT_FLAGS);
      ((Map<?,?>)RedstoneOracle.field(null,RedstoneTorchBlock.class,"RECENT_TOGGLES")).clear();
      probe.blockTicks=new LevelTicks<>(p->true);probe.fluidTicks=new LevelTicks<>(p->true);
      for(int cx=(MIN_X-16)>>4;cx<=(MAX_X+16)>>4;cx++)for(int cz=(MIN_Z-16)>>4;cz<=(MAX_Z+16)>>4;cz++){
        probe.blockTicks.addContainer(new ChunkPos(cx,cz),new LevelChunkTicks<>());probe.fluidTicks.addContainer(new ChunkPos(cx,cz),new LevelChunkTicks<>());
      }
      probe.cells=new HashMap<>();probe.entities=new HashMap<>();var cells=new JsonArray();
      for(int x=MIN_X-2;x<MAX_X+2;x++)for(int z=MIN_Z-2;z<MAX_Z+2;z++)for(int y=FLOOR_Y;y<=FLOOR_Y+2;y++){
        // Uneven ground, but for the scripted scenes' first half.
        if(y>FLOOR_Y&&(s%2==1||probe.cell(new BlockPos(x,y-1,z)).isAir()||random.nextInt(4)!=0))continue;
        var pos=new BlockPos(x,y,z);probe.cells.put(pos,stone);cells.add(RedstoneOracle.row(pos,Block.getId(stone)));
      }
      var scripted=new TreeMap<Integer,List<JsonArray>>();
      if(s%4==1)line(random,scripted);
      if(s%4==3)detector(random,scripted);
      // Random changes keep to a corner in the scripted scenes' halves, and to a small area to meet.
      int left=MIN_X+random.nextInt(MAX_X-MIN_X-8),right=left+8;boolean calm=s%8==5||s%8==7;
      var steps=new JsonArray();
      for(int t=0;t<TICKS;t++){
        probe.time=t;probe.writes=new JsonArray();probe.events=new JsonArray();probe.sounds=new JsonArray();
        probe.blockEvents=new JsonArray();probe.primed=new JsonArray();var results=new JsonArray();
        var before=RedstoneOracle.outputs(probe);var now=new ArrayList<JsonArray>(scripted.getOrDefault(t,List.of()));
        final int tick=t;probe.bodies.removeIf(b->b.until()<=tick);
        probe.blockTicks.tick(t,65536,(pos,block)->{try{tickBlock.invoke(probe,pos,block);}catch(Exception e){throw new RuntimeException(e);}});
        if(probe.fluidTicks.count()>0)throw new AssertionError("fluid ticks in a rail scene");
        if(t<ACTIVE&&!calm)for(int n=random.nextInt(4);n>0;n--){
          var pos=new BlockPos(left+random.nextInt(right-left),FLOOR_Y+(random.nextInt(6)==0?0:1+random.nextInt(3)),MIN_Z+random.nextInt(MAX_Z-MIN_Z));
          int roll=random.nextInt(100);
          if(roll<80)now.add(RedstoneOracle.action("set",pos,Block.getId(pick(random))));
          else if(roll<90){
            var levers=RedstoneOracle.cellsWhere(probe,st->st.is(Blocks.LEVER));
            if(!levers.isEmpty())now.add(RedstoneOracle.action("use",RedstoneOracle.any(random,levers),2+random.nextInt(4),1));
          }else{
            var rails=RedstoneOracle.cellsWhere(probe,st->st.is(Blocks.DETECTOR_RAIL));
            if(!rails.isEmpty())now.add(cart(random,RedstoneOracle.any(random,rails),random.nextInt(8)==0?random.nextInt(3):kind(random),t+1+random.nextInt(50)));
          }
        }
        for(var a:now){
          var pos=new BlockPos(a.get(1).getAsInt(),a.get(2).getAsInt(),a.get(3).getAsInt());
          switch(a.get(0).getAsString()){
            case "set"->probe.setBlock(pos,Block.stateById(a.get(4).getAsInt()),Block.UPDATE_ALL);
            case "placed"->{var st=probe.cell(pos);if(st.getBlock() instanceof DiodeBlock)st.getBlock().setPlacedBy(probe,pos,st,null,ItemStack.EMPTY);}
            case "use"->{
              user.setYRot(Direction.from3DDataValue(a.get(4).getAsInt()).toYRot());
              results.add(RedstoneOracle.usable(probe.cell(pos))&&probe.cell(pos).useWithoutItem(probe,user,
                new BlockHitResult(Vec3.atCenterOf(pos),Direction.UP,pos,false)).consumesAction()?1:0);
            }
            case "entity"->probe.bodies.add(new RedstoneOracle.Body(new AABB(a.get(4).getAsDouble(),a.get(5).getAsDouble(),a.get(6).getAsDouble(),
              a.get(7).getAsDouble(),a.get(8).getAsDouble(),a.get(9).getAsDouble()),a.get(10).getAsInt(),a.get(11).getAsInt()));
            default->throw new AssertionError(a);
          }
        }
        contacts(probe);
        var changes=new JsonArray();
        for(var e:new TreeMap<BlockPos,Integer>(RedstoneOracle.outputs(probe)).entrySet())
          if(e.getValue()!=(int)before.getOrDefault(e.getKey(),0)){changes.add(RedstoneOracle.row(e.getKey(),e.getValue()));tally.merge("comparator outputs",1,Integer::sum);}
        for(var w:probe.writes){
          var written=Block.stateById(w.getAsJsonArray().get(3).getAsInt());
          if(written.getBlock() instanceof BaseRailBlock block){
            var shape=written.getValue(block.getShapeProperty());
            tally.merge(shape.isSlope()?"slopes":shape==RailShape.NORTH_SOUTH||shape==RailShape.EAST_WEST?"straight":"curves",1,Integer::sum);
            if(block!=Blocks.RAIL&&written.getValue(BlockStateProperties.POWERED))tally.merge(block==Blocks.DETECTOR_RAIL?"pressed":"powered",1,Integer::sum);
          }
        }
        tally.merge("writes",probe.writes.size(),Integer::sum);
        if(!now.isEmpty()||!probe.writes.isEmpty()||!probe.events.isEmpty()||!probe.sounds.isEmpty()||!probe.blockEvents.isEmpty()||!changes.isEmpty()){
          var step=new JsonObject();step.addProperty("t",t);var acts=new JsonArray();now.forEach(acts::add);step.add("actions",acts);
          step.add("results",results);step.add("writes",probe.writes);step.add("events",probe.events);step.add("sounds",probe.sounds);
          step.add("block_events",probe.blockEvents);step.add("primed",probe.primed);step.add("outputs",changes);steps.add(step);
        }
      }
      var scene=new JsonObject();scene.addProperty("seed",levelSeed);scene.addProperty("tnt_explodes",true);
      scene.add("cells",cells);scene.add("steps",steps);scenes.add(scene);
    }
    var result=new JsonObject();result.add("scenes",scenes);
    Files.writeString(Path.of(out),new GsonBuilder().disableHtmlEscaping().create().toJson(result)+"\n");
    for(var key:List.of("slopes","curves","straight","powered","pressed","comparator outputs"))
      if(tally.getOrDefault(key,0)<100)throw new AssertionError("thin scenes: "+tally);
    System.out.println("PASS: "+sceneCount+" rail scenes of "+TICKS+" ticks; "+tally);
  }
}
