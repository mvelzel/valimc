import com.google.gson.*;
import java.lang.reflect.*;
import java.nio.file.*;
import java.util.*;
import java.util.function.Predicate;
import java.util.stream.Stream;
import net.minecraft.core.*;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.core.registries.Registries;
import net.minecraft.resources.Identifier;
import net.minecraft.resources.ResourceKey;
import net.minecraft.server.level.ServerLevel;
import net.minecraft.util.RandomSource;
import net.minecraft.world.Difficulty;
import net.minecraft.world.DifficultyInstance;
import net.minecraft.world.attribute.EnvironmentAttributes;
import net.minecraft.world.attribute.EnvironmentAttributeSystem;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.ai.village.poi.*;
import net.minecraft.world.entity.decoration.ArmorStand;
import net.minecraft.world.flag.FeatureFlags;
import net.minecraft.world.level.ChunkPos;
import net.minecraft.world.level.Level;
import net.minecraft.world.level.LightLayer;
import net.minecraft.world.level.biome.Biome;
import net.minecraft.world.level.biome.BiomeManager;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.block.state.properties.*;
import net.minecraft.world.level.chunk.ChunkAccess;
import net.minecraft.world.level.chunk.LevelChunk;
import net.minecraft.world.level.chunk.LevelChunkSection;
import net.minecraft.world.level.gamerules.GameRules;
import net.minecraft.world.level.levelgen.Heightmap;
import net.minecraft.world.level.lighting.LightEngine;
import net.minecraft.world.level.material.Fluid;
import net.minecraft.world.phys.*;
import net.minecraft.world.phys.shapes.Shapes;
import net.minecraft.world.ticks.LevelChunkTicks;
import net.minecraft.world.ticks.LevelTicks;

/**
 * Storms (VMC-039d), from pinned 26.3. Two modes:
 *
 * - `scenes OUT [SCENES [SEED]]`: what the weather does to the ground, over FireOracle's probe level
 *   (its scheduled ticks, biomes and lighting at the end of a tick, block light spread as
 *   `BlockLightEngine` spreads it). Each game tick applies its actions, runs the due block and
 *   fluid ticks, then for each 8 x 8 chunk section two chunks' `ServerLevel.tickThunder` and their
 *   `tickChunk` (whose sections are empty: precipitation alone), then ticks the lightning bolts.
 *   Actions: a set cell, rain starting or stopping, a cell's random tick (snow and ice melting),
 *   a bolt appearing. Per tick the cell writes in order and the events: level events, -2 a snow
 *   layer pushing up what stands on it, -3 a bolt hitting the entities around it, -4 the
 *   column a thunder roll struck (its target is `strikes`').
 * - `strikes OUT [CASES [SEED]]`: `ServerLevel.tickThunder` whole, from random seeds whose first
 *   roll strikes: the lightning rods and living entities around the column, the surface and the
 *   rain in; the bolt's place, whether it only shows, and the level random's state after.
 *
 * Usage: StormOracle (scenes|strikes) OUT [COUNT [SEED]]
 */
public class StormOracle {
  static final int MIN_X=120,MAX_X=136,MIN_Z=-8,MAX_Z=8,EDGE=24,HEIGHT=16,TICKS=400;
  static final int WIDTH=MAX_X-MIN_X+2*EDGE,DEPTH=MAX_Z-MIN_Z+2*EDGE;

  static class Probe extends FireOracle.Probe {
    int floor;boolean thundering;Map<BlockPos,Integer> light;
    /** `strikes` only: the rods by chunk, the living, the column heights and the local difficulty. */
    Stub.Pois pois;List<LivingEntity> living;DifficultyInstance local;Entity bolt;boolean trap;
    Probe(){super();}
    @Override public boolean isThundering(){return thundering;}
    @Override public BlockPos getHeightmapPos(Heightmap.Types kind,BlockPos pos){return new BlockPos(pos.getX(),getHeight(kind,pos.getX(),pos.getZ()),pos.getZ());}
    @Override public int getHeight(Heightmap.Types kind,int x,int z){
      int y=floor+HEIGHT;while(y>floor-2&&!kind.isOpaque().test(cell(new BlockPos(x,y-1,z))))y--;
      return y==floor-2?getMinY():y;
    }
    @Override public boolean canSeeSky(BlockPos pos){
      if(open!=null&&pois==null)return pos.getY()>=open[column(pos)];
      for(int y=pos.getY();y<floor+HEIGHT;y++)if(cell(new BlockPos(pos.getX(),y,pos.getZ())).getLightDampening()>0)return false;
      return true;
    }
    @Override public int getBrightness(LightLayer layer,BlockPos pos){
      if(layer!=LightLayer.BLOCK)throw new AssertionError("sky light");
      return light.getOrDefault(pos,0);
    }
    /** `ChunkSkyLightSources.isEdgeOccluded`: whether sky light stops above the cell under `pos`. */
    boolean edge(BlockPos pos){
      var above=cell(pos);var below=cell(pos.below());
      return below.getLightDampening()!=0||Shapes.faceShapeOccludes(LightEngine.getOcclusionShape(above,Direction.DOWN),LightEngine.getOcclusionShape(below,Direction.UP));
    }
    @Override void relight(Collection<BlockPos> written){
      if(written.isEmpty())return;
      var columns=new HashSet<Integer>();
      for(var pos:written)if(columns.add(column(pos))){
        int y=floor+HEIGHT;while(y>floor-2&&!edge(new BlockPos(pos.getX(),y,pos.getZ())))y--;
        open[column(pos)]=y;
      }
      light=new HashMap<>();var queue=new ArrayDeque<BlockPos>();
      for(var entry:cells.entrySet())if(entry.getValue().getLightEmission()>0){light.put(entry.getKey(),entry.getValue().getLightEmission());queue.add(entry.getKey());}
      while(!queue.isEmpty()){
        var from=queue.poll();int level=light.get(from);var state=cell(from);
        for(var direction:Direction.values()){
          var to=from.relative(direction);var into=cell(to);int next=level-Math.max(1,into.getLightDampening());
          if(next<=light.getOrDefault(to,0)||to.getY()>floor+HEIGHT+16)continue;
          if(Shapes.faceShapeOccludes(LightEngine.getOcclusionShape(state,direction),LightEngine.getOcclusionShape(into,direction.getOpposite())))continue;
          light.put(to,next);queue.add(to);
        }
      }
    }
    @Override protected BlockPos findLightningTargetAround(BlockPos pos){
      if(pois!=null)return super.findLightningTargetAround(pos);
      events.add(FluidOracle.row(new BlockPos(pos.getX(),0,pos.getZ()),-4,0));return pos.below(1000);
    }
    @Override public boolean isRainingAt(BlockPos pos){return (pois!=null||pos.getY()>-500)&&super.isRainingAt(pos);}
    @Override public PoiManager getPoiManager(){return pois;}
    @SuppressWarnings("unchecked") @Override public <T extends Entity> List<T> getEntitiesOfClass(Class<T> kind,AABB box,Predicate<? super T> filter){
      var out=new ArrayList<T>();
      for(var entity:living)if(entity.getBoundingBox().intersects(box)&&filter.test((T)entity))out.add((T)entity);
      return out;
    }
    @Override public List<Entity> getEntities(Entity except,AABB box,Predicate<? super Entity> filter){
      if(except==null){if(cell(BlockPos.containing(box.minX,box.minY,box.minZ)).is(Blocks.SNOW))events.add(FluidOracle.row(BlockPos.containing(box.minX,box.minY,box.minZ),-2,0));}
      // A bolt that ends looks for the players that saw it, within fifteen blocks.
      else if(box.getXsize()<10.0)events.add(FluidOracle.row(except.blockPosition(),-3,0));
      return List.of();
    }
    @Override public DifficultyInstance getCurrentDifficultyAt(BlockPos pos){return local;}
    @Override public boolean addFreshEntity(Entity entity){
      if(pois==null)return super.addFreshEntity(entity);
      if(entity instanceof LightningBolt)bolt=entity;else trap=true;
      return true;
    }
  }

  static class Stub extends ArmorStand {
    BlockPos at;boolean alive;
    Stub(){super(null,null);}
    @Override public boolean isAlive(){return alive;}
    @Override public BlockPos blockPosition(){return at;}

    static class Pois extends PoiManager {
      Map<Long,List<PoiRecord>> rods;
      Pois(){super(null,null,null,false,null,null,null);}
      @Override public Stream<PoiRecord> getInChunk(Predicate<Holder<PoiType>> filter,ChunkPos chunk,PoiManager.Occupancy occupancy){
        return rods.getOrDefault(chunk.pack(),List.of()).stream().filter(r->filter.test(r.getPoiType()));
      }
    }
  }

  public static void main(String[] args)throws Exception{
    switch(args[0]){
      case "scenes"->scenes(args[1],args.length>2?Integer.parseInt(args[2]):72,args.length>3?Long.parseLong(args[3]):39_001L);
      case "strikes"->strikes(args[1],args.length>2?Integer.parseInt(args[2]):900,args.length>3?Long.parseLong(args[3]):39_002L);
      default->throw new IllegalArgumentException(args[0]);
    }
  }

  static sun.misc.Unsafe unsafe()throws Exception{
    var field=sun.misc.Unsafe.class.getDeclaredField("theUnsafe");field.setAccessible(true);return (sun.misc.Unsafe)field.get(null);
  }
  static void set(Class<?> owner,String name,Object target,Object value)throws Exception{
    var field=owner.getDeclaredField(name);field.setAccessible(true);
    if(field.getType()==int.class)field.setInt(target,(Integer)value);else field.set(target,value);
  }

  static final class Scene {
    final Random random;final Probe probe;final JsonArray cells=new JsonArray();
    final TreeMap<Integer,List<JsonArray>> actions=new TreeMap<>();
    Scene(Random random,Probe probe){this.random=random;this.probe=probe;}
    void put(int x,int y,int z,BlockState state){
      var pos=new BlockPos(x,y,z);probe.cells.put(pos,state);cells.add(FluidOracle.row(pos,Block.getId(state)));
    }
    void act(int t,String kind,int... values){
      var row=new JsonArray();row.add(kind);for(int v:values)row.add(v);
      actions.computeIfAbsent(t,k->new ArrayList<>()).add(row);
    }
    int x(){return MIN_X+random.nextInt(MAX_X-MIN_X);}
    int z(){return MIN_Z+random.nextInt(MAX_Z-MIN_Z);}
    BlockState any(BlockState... states){return states[random.nextInt(states.length)];}
  }

  static BlockState state(Block block){return block.defaultBlockState();}
  static BlockState named(String name){
    var block=BuiltInRegistries.BLOCK.getValue(Identifier.parse(name));
    if(block==Blocks.AIR)throw new AssertionError(name);
    return block.defaultBlockState();
  }

  /** What the precipitation lands on. */
  static BlockState ground(Scene scene){
    var r=scene.random;
    return switch(r.nextInt(30)){
      case 0,20,21,22,23->state(Blocks.CAULDRON);
      case 1,24,25->state(Blocks.WATER_CAULDRON).setValue(LayeredCauldronBlock.LEVEL,1+r.nextInt(3));
      case 2,26,27->state(Blocks.POWDER_SNOW_CAULDRON).setValue(LayeredCauldronBlock.LEVEL,1+r.nextInt(3));
      case 3->state(Blocks.LAVA_CAULDRON);
      case 4->state(Blocks.ICE);
      case 5->state(Blocks.PACKED_ICE);
      case 6->state(Blocks.OAK_SLAB).setValue(SlabBlock.TYPE,SlabType.values()[r.nextInt(3)]);
      case 7->state(Blocks.OAK_LEAVES).setValue(LeavesBlock.PERSISTENT,true);
      case 8->state(Blocks.SOUL_SAND);
      case 9->state(Blocks.DIRT_PATH);
      case 10->state(Blocks.GLASS);
      case 11->state(Blocks.SNOW_BLOCK);
      case 12->state(Blocks.MUD);
      case 13->state(Blocks.SHORT_GRASS);
      case 14->state(Blocks.SNOW).setValue(SnowLayerBlock.LAYERS,1+r.nextInt(8));
      case 15->state(Blocks.OAK_FENCE);
      case 16->state(Blocks.OAK_STAIRS).setValue(StairBlock.HALF,r.nextBoolean()?Half.TOP:Half.BOTTOM);
      case 17->state(Blocks.HONEY_BLOCK);
      case 18->state(Blocks.BARRIER);
      default->state(Blocks.OAK_PLANKS);
    };
  }

  static final String[] AGES={"","exposed_","weathered_","oxidized_"};
  /** Copper of any age, waxed at times. */
  static BlockState copper(Scene scene){
    var r=scene.random;var age=AGES[r.nextInt(4)];var wax=r.nextInt(4)==0?"waxed_":"";
    return switch(r.nextInt(5)){
      // No copper bulb: what powers it is not in the block rules.
      case 0->named(wax+age+"cut_copper");
      case 1->named(wax+age+"cut_copper_slab").setValue(SlabBlock.TYPE,SlabType.values()[r.nextInt(3)]);
      case 2->named(wax+age+"copper_grate");
      case 3->named(wax+(age.isEmpty()?"chiseled_copper":age+"chiseled_copper"));
      default->named(wax+(age.isEmpty()?"copper_block":age+"copper"));
    };
  }
  static BlockState rod(Scene scene){
    var r=scene.random;
    return named((r.nextInt(3)==0?"waxed_":"")+AGES[r.nextInt(4)]+"lightning_rod").setValue(LightningRodBlock.FACING,r.nextInt(3)==0?Direction.values()[r.nextInt(6)]:Direction.UP);
  }

  /** The dimension's attributes and its biomes' fire burnout, as FireOracle layers them. */
  static EnvironmentAttributeSystem attributes(Probe probe){
    var burnout=EnvironmentAttributes.INCREASED_FIRE_BURNOUT;var biomes=probe.biomes;
    return EnvironmentAttributeSystem.builder().addConstantLayer(probe.type.attributes()).addPositionalLayer(burnout,
      (base,pos,weights)->biomes.getNoiseBiomeAtPosition(pos.x,pos.y,pos.z).value().getAttributes().applyModifier(burnout,base)).build();
  }

  static void scenes(String out,int count,long seed)throws Exception{
    var probe=FluidOracle.probe(Probe.class,seed);var random=new Random(seed);var unsafe=unsafe();
    probe.open=new int[WIDTH*DEPTH];probe.living=List.of();
    Method tickBlock=ServerLevel.class.getDeclaredMethod("tickBlock",BlockPos.class,Block.class);tickBlock.setAccessible(true);
    Method tickFluid=ServerLevel.class.getDeclaredMethod("tickFluid",BlockPos.class,Fluid.class);tickFluid.setAccessible(true);
    var levelRandom=Level.class.getDeclaredField("random");levelRandom.setAccessible(true);
    var names=List.of("snowy_plains","frozen_ocean","deep_frozen_ocean","ice_spikes","snowy_taiga","taiga","grove","frozen_peaks","windswept_hills","plains","desert","savanna");
    var lookup=FluidOracle.PROBE_LOOKUP.lookupOrThrow(Registries.BIOME);
    probe.dimension=Level.OVERWORLD;
    probe.type=FluidOracle.PROBE_LOOKUP.lookupOrThrow(Registries.DIMENSION_TYPE).getOrThrow(ResourceKey.create(Registries.DIMENSION_TYPE,Identifier.parse("minecraft:overworld"))).value();
    // Per section of the replay's group two of its chunks.
    var chunks=new LevelChunk[4][2];int[][] order={{6,-1},{8,-1},{6,0},{8,0}};
    for(int i=0;i<4;i++)for(int j=0;j<2;j++){
      var chunk=(LevelChunk)unsafe.allocateInstance(LevelChunk.class);
      set(ChunkAccess.class,"chunkPos",chunk,new ChunkPos(order[i][0]+j,order[i][1]));set(ChunkAccess.class,"sections",chunk,new LevelChunkSection[0]);chunks[i][j]=chunk;
    }
    var scenes=new JsonArray();
    int snow=0,layers=0,ice=0,melted=0,filled=0,strikes=0,hits=0,powered=0,cleaned=0,fires=0,raised=0;
    for(int s=0;s<count;s++){
      long levelSeed=random.nextLong(),zoomSeed=random.nextLong();
      // One scene in four starts with a strike.
      if(s%4==0)while(RandomSource.create(levelSeed).nextInt(100000)!=0)levelSeed=random.nextLong();
      probe.random=RandomSource.create(levelSeed);levelRandom.set(probe,probe.random);
      int positions=random.nextInt();set(Level.class,"randValue",probe,positions);
      var scene=new Scene(random,probe);probe.floor=List.of(60,60,96,170).get(random.nextInt(4));int floor=probe.floor;
      var biomes=List.of(names.get(random.nextInt(names.size())),names.get(random.nextInt(names.size())));
      var pair=biomes.stream().map(n->(Holder<Biome>)lookup.getOrThrow(ResourceKey.create(Registries.BIOME,Identifier.parse("minecraft:"+n)))).toList();
      probe.biomes=new BiomeManager((qx,qy,qz)->pair.get(qx<128>>2?0:1),zoomSeed);probe.attributes=attributes(probe);
      probe.time=0;probe.subTick=0;probe.entityIds=0;probe.rules=new GameRules(FeatureFlags.DEFAULT_FLAGS);
      int height=List.of(0,1,1,2,4,8,12).get(random.nextInt(7));probe.rules.set(GameRules.MAX_SNOW_ACCUMULATION_HEIGHT,height,null);
      probe.difficulty=Difficulty.values()[random.nextInt(4)];
      probe.radius=random.nextInt(4)==0?8+random.nextInt(12):-1;probe.player=new Vec3(MIN_X+random.nextDouble()*4,floor+1,MIN_Z+random.nextDouble()*16);
      probe.raining=random.nextInt(4)!=0;boolean rain=probe.raining,thunder=s%4==0||random.nextBoolean();probe.thundering=thunder;
      if(s%4==0)probe.raining=rain=true;
      boolean now0=rain;for(int i=0;i<2;i++){scene.act(120+i*130+random.nextInt(100),"rain",now0?0:1);now0=!now0;}
      probe.blockTicks=new LevelTicks<>(p->true);probe.fluidTicks=new LevelTicks<>(p->true);
      for(int cx=(MIN_X-EDGE)>>4;cx<=(MAX_X+EDGE)>>4;cx++)for(int cz=(MIN_Z-EDGE)>>4;cz<=(MAX_Z+EDGE)>>4;cz++){
        probe.blockTicks.addContainer(new ChunkPos(cx,cz),new LevelChunkTicks<>());probe.fluidTicks.addContainer(new ChunkPos(cx,cz),new LevelChunkTicks<>());
      }
      probe.cells=new HashMap<>();
      boolean pond=s%3==0,coppery=s%3==1;
      for(int x=MIN_X-EDGE;x<MAX_X+EDGE;x++)for(int z=MIN_Z-EDGE;z<MAX_Z+EDGE;z++){
        boolean inside=x>=MIN_X&&x<MAX_X&&z>=MIN_Z&&z<MAX_Z;
        scene.put(x,floor-1,z,state(Blocks.STONE));
        // Around the scene snow piles on grass, or nothing happens at all.
        scene.put(x,floor,z,pond&&inside&&random.nextInt(12)!=0?state(Blocks.WATER):coppery&&inside&&random.nextInt(4)!=0?copper(scene):state(random.nextBoolean()?Blocks.GRASS_BLOCK:Blocks.STONE));
      }
      if(!pond)for(int i=0;i<(coppery?30:110);i++)scene.put(scene.x(),floor+1,scene.z(),coppery?copper(scene):ground(scene));
      else for(int i=0;i<12;i++)scene.put(scene.x(),floor,scene.z(),scene.any(state(Blocks.ICE),state(Blocks.WATER).setValue(LiquidBlock.LEVEL,1+random.nextInt(7)),state(Blocks.LILY_PAD),state(Blocks.OAK_SLAB).setValue(SlabBlock.WATERLOGGED,true)));
      var lamps=new BlockState[]{state(Blocks.TORCH),state(Blocks.GLOWSTONE),state(Blocks.REDSTONE_TORCH),state(Blocks.SEA_LANTERN)};
      for(int i=random.nextInt(4);i>0;i--)scene.put(scene.x(),floor+1,scene.z(),scene.any(lamps));
      for(int i=0;i<4;i++)scene.act(random.nextInt(TICKS),"set",scene.x(),floor+1+random.nextInt(2),scene.z(),Block.getId(scene.any(lamps[1],lamps[3],state(Blocks.AIR),state(Blocks.STONE))));
      if(random.nextInt(3)==0)for(int x=MIN_X;x<MIN_X+6;x++)for(int z=MIN_Z;z<MIN_Z+6;z++)scene.put(x,floor+5,z,state(Blocks.STONE));
      // Snow and ice melt at random ticks near light.
      for(int t=0;t<TICKS;t++)if(random.nextInt(2)==0)scene.act(t,"random",MIN_X,floor,MIN_Z);
      int bolts=coppery?6:s%4==0?2:random.nextInt(3);
      for(int i=0;i<bolts;i++){
        int x=scene.x(),z=scene.z();
        if(random.nextInt(3)!=0){
          int y=probe.getHeight(Heightmap.Types.MOTION_BLOCKING,x,z);var placed=rod(scene);scene.put(x,y,z,placed);
          var behind=new BlockPos(x,y,z).relative(placed.getValue(LightningRodBlock.FACING).getOpposite());
          if(random.nextBoolean()&&probe.cell(behind).isAir())scene.put(behind.getX(),behind.getY(),behind.getZ(),state(Blocks.REDSTONE_LAMP));
        }
        for(int again=random.nextInt(2);again>=0;again--)scene.act(random.nextInt(TICKS-60),"bolt",x,0,z,random.nextInt(),random.nextInt(8)==0?1:0);
      }
      var steps=new JsonArray();var last=new HashMap<>(probe.cells);probe.relight(last.keySet());var alive=new ArrayList<LightningBolt>();
      for(int t=0;t<TICKS;t++){
        probe.time=t;probe.writes=new JsonArray();probe.events=new JsonArray();
        var now=new ArrayList<>(scene.actions.getOrDefault(t,List.of()));var born=new ArrayList<JsonArray>();var idle=new ArrayList<JsonArray>();
        for(var action:now){
          switch(action.get(0).getAsString()){
            case "set"->probe.setBlock(new BlockPos(action.get(1).getAsInt(),action.get(2).getAsInt(),action.get(3).getAsInt()),Block.stateById(action.get(4).getAsInt()),Block.UPDATE_ALL);
            case "rain"->probe.raining=action.get(1).getAsInt()==1;
            case "random"->{
              var cold=new ArrayList<BlockPos>();
              for(var entry:probe.cells.entrySet())if(entry.getValue().is(Blocks.SNOW)||entry.getValue().is(Blocks.ICE))cold.add(entry.getKey());
              cold.removeIf(p->probe.light.getOrDefault(p,0)==0&&p.getX()%5!=0);cold.sort(Comparator.naturalOrder());
              if(cold.isEmpty())idle.add(action);
              else{
                var pos=cold.get(random.nextInt(cold.size()));action.set(1,new JsonPrimitive(pos.getX()));action.set(2,new JsonPrimitive(pos.getY()));action.set(3,new JsonPrimitive(pos.getZ()));
                var before=probe.cell(pos);before.randomTick(probe,pos,probe.random);if(probe.cell(pos)!=before)melted++;
              }
            }
            default->born.add(action);
          }
        }
        now.removeAll(idle);
        probe.blockTicks.tick(t,65536,(pos,block)->FluidOracle.invoke(tickBlock,probe,pos,block));
        probe.fluidTicks.tick(t,65536,(pos,fluid)->FluidOracle.invoke(tickFluid,probe,pos,fluid));
        for(var section:chunks){
          for(var chunk:section)probe.tickThunder(chunk);
          for(var chunk:section)probe.tickChunk(chunk,SPEED);
        }
        for(var action:born){
          int x=action.get(1).getAsInt(),z=action.get(3).getAsInt(),y=probe.getHeight(Heightmap.Types.MOTION_BLOCKING,x,z);action.set(2,new JsonPrimitive(y));
          // `baseTick` reads the chunks around it for nothing a bolt does.
          var bolt=new LightningBolt(EntityTypes.LIGHTNING_BOLT,probe){@Override public void baseTick(){}};bolt.snapTo(Vec3.atBottomCenterOf(new BlockPos(x,y,z)));
          bolt.setVisualOnly(action.get(5).getAsInt()==1);
          // Its fields as the constructor draws them, from a random that can be replayed.
          var own=RandomSource.create(action.get(4).getAsInt());set(Entity.class,"random",bolt,own);
          own.nextLong();set(LightningBolt.class,"flashes",bolt,own.nextInt(3)+1);alive.add(bolt);
        }
        for(var bolt:alive)bolt.tick();
        alive.removeIf(Entity::isRemoved);
        var changed=new HashSet<BlockPos>();
        for(var w:probe.writes){
          var row=w.getAsJsonArray();var pos=new BlockPos(row.get(0).getAsInt(),row.get(1).getAsInt(),row.get(2).getAsInt());
          var written=Block.stateById(row.get(3).getAsInt());var old=last.getOrDefault(pos,state(Blocks.AIR));changed.add(pos);
          if(written.is(Blocks.SNOW))if(old.is(Blocks.SNOW))layers++;else snow++;
          if(written.is(Blocks.ICE))ice++;
          if(written.is(Blocks.FIRE))fires++;
          if(written.getBlock() instanceof LayeredCauldronBlock)filled++;
          if(written.getBlock() instanceof LightningRodBlock&&written.getValue(LightningRodBlock.POWERED))powered++;
        }
        for(var e:probe.events){
          var row=e.getAsJsonArray();int kind=row.get(3).getAsInt();
          if(kind==-2)raised++;if(kind==-3)hits++;if(kind==-4)strikes++;if(kind==3002&&row.get(4).getAsInt()==-1)cleaned++;
        }
        for(var pos:changed)last.put(pos,probe.cell(pos));probe.relight(changed);
        var step=new JsonObject();step.addProperty("t",t);var acts=new JsonArray();now.forEach(acts::add);step.add("actions",acts);
        step.add("items",new JsonArray());step.add("writes",probe.writes);step.add("events",probe.events);steps.add(step);
      }
      var row=new JsonObject();row.addProperty("seed",levelSeed);row.addProperty("zoom_seed",zoomSeed);row.addProperty("dimension","minecraft:overworld");
      row.addProperty("positions",positions);row.addProperty("random_tick_speed",SPEED);row.addProperty("snow_height",height);row.addProperty("thundering",thunder);
      row.addProperty("difficulty",probe.difficulty.getId());row.addProperty("raining",rain);row.addProperty("tnt_explodes",true);
      row.addProperty("radius",probe.radius);var player=new JsonArray();player.add(probe.player.x);player.add(probe.player.y);player.add(probe.player.z);row.add("player",player);
      var biomeRow=new JsonArray();biomes.forEach(n->biomeRow.add("minecraft:"+n));row.add("biomes",biomeRow);
      row.addProperty("water_conversion",true);row.addProperty("lava_conversion",false);row.addProperty("fire_spread",true);
      row.add("cells",scene.cells);row.add("steps",steps);scenes.add(row);
    }
    var result=new JsonObject();result.addProperty("ticks",TICKS);result.add("scenes",scenes);
    Files.writeString(Path.of(out),new Gson().toJson(result)+"\n");
    var tally="snow fell on "+snow+" cells and grew "+layers+" layers ("+raised+" pushing up), "+ice+" water froze, "+melted+" melted, "+filled+" cauldron levels, "
      +strikes+" thunder rolls struck, bolts hit "+hits+" times, lit "+fires+" fires, powered "+powered+" rods and cleaned "+cleaned+" copper";
    if(snow<1500||layers<2000||ice<800||melted<100||filled<20||strikes<15||hits<300||powered<40||cleaned<400||fires<100)throw new AssertionError("thin scenes: "+tally);
    System.out.println("PASS: "+count+" storms of "+TICKS+" ticks: "+tally);
  }
  static final int SPEED=48;

  static void strikes(String out,int count,long seed)throws Exception{
    var probe=FluidOracle.probe(Probe.class,seed);var random=new Random(seed);var unsafe=unsafe();
    var levelRandom=Level.class.getDeclaredField("random");levelRandom.setAccessible(true);
    var state=net.minecraft.world.level.levelgen.LegacyRandomSource.class.getDeclaredField("seed");state.setAccessible(true);
    var biomes=FluidOracle.PROBE_LOOKUP.lookupOrThrow(Registries.BIOME);
    probe.dimension=Level.OVERWORLD;probe.raining=true;probe.thundering=true;
    probe.type=FluidOracle.PROBE_LOOKUP.lookupOrThrow(Registries.DIMENSION_TYPE).getOrThrow(ResourceKey.create(Registries.DIMENSION_TYPE,Identifier.parse("minecraft:overworld"))).value();
    probe.attributes=EnvironmentAttributeSystem.builder().addConstantLayer(probe.type.attributes()).build();
    Holder<PoiType> rodType=BuiltInRegistries.POINT_OF_INTEREST_TYPE.getOrThrow(PoiTypes.LIGHTNING_ROD);
    var cases=new JsonArray();int bolts=0,traps=0,toRod=0,toEntity=0,dry=0;
    for(int n=0;n<count;n++){
      long levelSeed=random.nextLong();while(RandomSource.create(levelSeed).nextInt(100000)!=0)levelSeed=random.nextLong();
      probe.random=RandomSource.create(levelSeed);levelRandom.set(probe,probe.random);
      int positions=random.nextInt();set(Level.class,"randValue",probe,positions);
      var biome=random.nextInt(6)==0?"desert":random.nextInt(6)==0?"snowy_plains":"plains";
      var holder=biomes.getOrThrow(ResourceKey.create(Registries.BIOME,Identifier.parse("minecraft:"+biome)));
      probe.biomes=new BiomeManager((qx,qy,qz)->holder,0L);probe.rules=new GameRules(FeatureFlags.DEFAULT_FLAGS);
      boolean mobs=random.nextInt(5)!=0;probe.rules.set(GameRules.SPAWN_MOBS,mobs,null);
      // The hardest local difficulty still traps one strike in fifteen.
      var difficulty=Difficulty.values()[random.nextInt(4)];long world=random.nextInt(3_000_000);float moon=random.nextInt(5)/4F;
      probe.local=new DifficultyInstance(difficulty,world,0L,moon);
      var chunk=new ChunkPos(random.nextInt(5)-2,random.nextInt(5)-2);probe.floor=60;probe.cells=new HashMap<>();
      var cells=new JsonArray();
      // Flat stone, a hole to the void under some columns, and towers around.
      boolean empty=random.nextInt(8)==0;
      for(int x=chunk.getMinBlockX()-4;x<chunk.getMinBlockX()+20;x++)for(int z=chunk.getMinBlockZ()-4;z<chunk.getMinBlockZ()+20;z++){
        if(empty&&random.nextInt(4)!=0)continue;
        int y=60+(random.nextInt(6)==0?random.nextInt(8):0);var pos=new BlockPos(x,y,z);
        var block=state(random.nextInt(9)==0?Blocks.GLASS:Blocks.STONE);probe.cells.put(pos,block);cells.add(FluidOracle.row(pos,Block.getId(block)));
      }
      probe.pois=(Stub.Pois)unsafe.allocateInstance(Stub.Pois.class);probe.pois.rods=new HashMap<>();
      if(random.nextInt(2)==0)for(int i=1+random.nextInt(5);i>0;i--){
        int reach=random.nextInt(3)==0?140:20;
        var pos=new BlockPos(chunk.getMinBlockX()+8+random.nextInt(2*reach)-reach,60+random.nextInt(10),chunk.getMinBlockZ()+8+random.nextInt(2*reach)-reach);
        if(probe.cells.containsKey(pos))continue;
        var rod=named("lightning_rod");probe.cells.put(pos,rod);cells.add(FluidOracle.row(pos,Block.getId(rod)));
        if(random.nextInt(4)==0){var roof=pos.above();probe.cells.put(roof,state(Blocks.GLASS));cells.add(FluidOracle.row(roof,Block.getId(state(Blocks.GLASS))));}
        probe.pois.rods.computeIfAbsent(ChunkPos.containing(pos).pack(),k->new ArrayList<>()).add(new PoiRecord(pos,rodType,()->{}));
      }
      // Section by section, then in the order `PoiSection` keeps them: one POI type, by position here.
      for(var list:probe.pois.rods.values())list.sort(Comparator.comparingInt((PoiRecord r)->r.getPos().getY()>>4).thenComparing(r->r.getPos()));
      probe.living=new ArrayList<>();var living=new JsonArray();
      for(int i=random.nextInt(6);i>0;i--){
        double x=chunk.getMinBlockX()+random.nextDouble()*20-2,y=60+random.nextInt(12)+random.nextInt(2)*0.5,z=chunk.getMinBlockZ()+random.nextDouble()*20-2;
        var stub=(Stub)unsafe.allocateInstance(Stub.class);stub.at=BlockPos.containing(x,y,z);stub.alive=random.nextInt(5)!=0;
        stub.setBoundingBox(new AABB(x-0.3,y,z-0.3,x+0.3,y+1.8,z+0.3));probe.living.add(stub);
        var row=new JsonArray();row.add(x);row.add(y);row.add(z);row.add(stub.alive);living.add(row);
      }
      probe.bolt=null;probe.trap=false;
      var ticked=(LevelChunk)unsafe.allocateInstance(LevelChunk.class);set(ChunkAccess.class,"chunkPos",ticked,chunk);
      probe.tickThunder(ticked);
      var row=new JsonObject();row.addProperty("seed",levelSeed);row.addProperty("positions",positions);
      row.addProperty("chunk_x",chunk.x());row.addProperty("chunk_z",chunk.z());row.addProperty("biome","minecraft:"+biome);
      row.addProperty("spawn_mobs",mobs);row.addProperty("difficulty",difficulty.getSerializedName());row.addProperty("ticks",world);row.addProperty("moon",moon);
      row.add("cells",cells);row.add("living",living);
      if(probe.bolt==null)dry++;
      else{
        var only=LightningBolt.class.getDeclaredField("visualOnly");only.setAccessible(true);
        var at=new JsonArray();at.add(probe.bolt.getX());at.add(probe.bolt.getY());at.add(probe.bolt.getZ());row.add("bolt",at);
        if(only.getBoolean(probe.bolt)!=probe.trap)throw new AssertionError("a trap's bolt only shows");
        row.addProperty("trap",probe.trap);bolts++;if(probe.trap)traps++;
        var below=probe.cell(BlockPos.containing(probe.bolt.position()).below());if(below.getBlock() instanceof LightningRodBlock)toRod++;
        for(var entity:probe.living)if(entity.blockPosition().equals(probe.bolt.blockPosition())){toEntity++;break;}
      }
      row.addProperty("random",String.valueOf(((java.util.concurrent.atomic.AtomicLong)state.get(probe.random)).get()));cases.add(row);
    }
    var result=new JsonObject();result.add("cases",cases);Files.writeString(Path.of(out),new Gson().toJson(result)+"\n");
    if(bolts<count/2||traps<2||toRod<40||toEntity<40||dry<40)throw new AssertionError("thin strikes: "+bolts+" bolts, "+traps+" traps, "+toRod+" rods, "+toEntity+" entities, "+dry+" dry");
    System.out.println("PASS: "+count+" strikes: "+bolts+" bolts, "+traps+" skeleton traps, "+toRod+" on rods, "+toEntity+" on entities, "+dry+" where it does not rain");
  }
}
