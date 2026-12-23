import com.google.gson.*;
import java.lang.reflect.Method;
import java.nio.file.*;
import java.util.*;
import java.util.function.Supplier;
import net.minecraft.core.*;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.core.registries.Registries;
import net.minecraft.resources.ResourceKey;
import net.minecraft.server.level.ServerLevel;
import net.minecraft.util.RandomSource;
import net.minecraft.world.Difficulty;
import net.minecraft.world.attribute.EnvironmentAttributes;
import net.minecraft.world.attribute.EnvironmentAttributeSystem;
import net.minecraft.world.entity.Entity;
import net.minecraft.world.entity.item.PrimedTnt;
import net.minecraft.world.flag.FeatureFlags;
import net.minecraft.world.level.Level;
import net.minecraft.world.level.biome.Biome;
import net.minecraft.world.level.biome.BiomeManager;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.block.state.properties.*;
import net.minecraft.world.level.dimension.DimensionType;
import net.minecraft.world.level.gamerules.GameRules;
import net.minecraft.world.level.levelgen.Heightmap;
import net.minecraft.world.level.material.Fluid;
import net.minecraft.world.phys.Vec3;
import net.minecraft.world.ticks.LevelChunkTicks;
import net.minecraft.world.ticks.LevelTicks;

/**
 * Fire (VMC-031c), from pinned 26.3. Two modes:
 *
 * - `facts OUT`: `odds`: per block that burns its ignite and burn odds (`FireBlock.setFlammable`);
 *   `increased_burnout`: the biomes that set `increased_fire_burnout`; no dimension type sets it.
 * - `scenes OUT [SCENES [SEED]]`: whole fires over a probe level whose block and fluid ticks are
 *   vanilla's own `LevelTicks` (FluidOracle's), fire's ticks included. Scenes straddle chunk and
 *   8 x 8 chunk section lines and two biomes: woods, houses, netherrack and magma floors, lava
 *   beside planks, TNT, portal frames, roofs over half the scene, in each dimension, difficulty and
 *   weather, near a player or not. Each game tick applies its actions (`setBlock(UPDATE_ALL)`,
 *   rain starting or stopping, a random tick of a lava cell), then runs the due block and fluid
 *   ticks. Rain reads the sky light of the tick's start (the light engine runs after the tick), the
 *   motion blocking heights as they are and the biome through `BiomeManager`. Per tick the cell
 *   writes in order, the level events and the TNT primed (event -1).
 *
 * Usage: FireOracle (facts|scenes) OUT [SCENES [SEED]]
 */
public class FireOracle {
  static final int FLOOR_Y=60,MIN_X=120,MAX_X=136,MIN_Z=-8,MAX_Z=8,TOP_Y=76,TICKS=600;
  /** Bare ground around the scene, for the Nether's lava to run out on. */
  static final int EDGE=24;

  static class Probe extends FluidOracle.Probe {
    boolean raining;Difficulty difficulty;ResourceKey<Level> dimension;DimensionType type;BiomeManager biomes;
    int radius,entityIds;Vec3 player;
    /** Per column (z, then x) the lowest cell open to the sky at the tick's start. */
    int[] open;
    Probe(){super();}
    @Override public boolean isRaining(){return raining;}
    @Override public Difficulty getDifficulty(){return difficulty;}
    @Override public ResourceKey<Level> dimension(){return dimension;}
    @Override public DimensionType dimensionType(){return type;}
    @Override public BiomeManager getBiomeManager(){return biomes;}
    @Override public Holder<Biome> getBiome(BlockPos pos){return biomes.getBiome(pos);}
    @Override public int getSeaLevel(){return 63;}
    @Override public int getNextEntityId(){return ++entityIds;}
    @Override public boolean canSeeSky(BlockPos pos){return pos.getY()>=open[column(pos)];}
    @Override public BlockPos getHeightmapPos(Heightmap.Types kind,BlockPos pos){
      int y=TOP_Y;while(y>FLOOR_Y-1&&!kind.isOpaque().test(cell(new BlockPos(pos.getX(),y-1,pos.getZ()))))y--;
      return new BlockPos(pos.getX(),y,pos.getZ());
    }
    @Override public boolean canSpreadFireAround(BlockPos pos){return radius==-1||player.distanceTo(new Vec3(pos))<radius;}
    @Override public void playSound(Entity except,double x,double y,double z,net.minecraft.sounds.SoundEvent sound,net.minecraft.sounds.SoundSource source,float volume,float pitch){}
    @Override public boolean addFreshEntity(Entity entity){
      if(!(entity instanceof PrimedTnt))throw new AssertionError("spawned "+entity);
      events.add(FluidOracle.row(BlockPos.containing(entity.getX(),entity.getY(),entity.getZ()),-1,0));return true;
    }
    static int column(BlockPos pos){return (pos.getZ()-MIN_Z+EDGE)*(MAX_X-MIN_X+2*EDGE)+pos.getX()-MIN_X+EDGE;}
    /** Read the sky light again in the columns of the written cells. */
    void relight(Collection<BlockPos> written){
      var columns=new HashSet<Integer>();
      for(var pos:written)if(columns.add(column(pos))){
        int y=TOP_Y;while(y>FLOOR_Y-1&&cell(new BlockPos(pos.getX(),y-1,pos.getZ())).getLightDampening()==0)y--;
        open[column(pos)]=y;
      }
    }
  }

  public static void main(String[] args)throws Exception{
    switch(args[0]){
      case "facts"->facts(args[1]);
      case "scenes"->scenes(args[1],args.length>2?Integer.parseInt(args[2]):80,args.length>3?Long.parseLong(args[3]):31_003L);
      default->throw new IllegalArgumentException(args[0]);
    }
  }

  static void facts(String out)throws Exception{
    FluidOracle.probe(0);
    var ignite=FireBlock.class.getDeclaredMethod("getIgniteOdds",BlockState.class);ignite.setAccessible(true);
    var burn=FireBlock.class.getDeclaredMethod("getBurnOdds",BlockState.class);burn.setAccessible(true);
    var odds=new JsonObject();
    for(var block:BuiltInRegistries.BLOCK){
      int i=0,b=0;
      for(var state:block.getStateDefinition().getPossibleStates()){
        int si=(int)ignite.invoke(Blocks.FIRE,state),sb=(int)burn.invoke(Blocks.FIRE,state);
        boolean wet=state.hasProperty(BlockStateProperties.WATERLOGGED)&&state.getValue(BlockStateProperties.WATERLOGGED);
        if(wet){if(si!=0||sb!=0)throw new AssertionError("burns waterlogged: "+state);continue;}
        if(state!=block.getStateDefinition().getPossibleStates().getFirst()&&i+b!=0&&(si!=i||sb!=b))throw new AssertionError("odds by state: "+block);
        i=si;b=sb;
      }
      if((i>0)!=(b>0))throw new AssertionError("half flammable "+block);
      if(i>0){var row=new JsonArray();row.add(i);row.add(b);odds.add(BuiltInRegistries.BLOCK.getKey(block).getPath(),row);}
    }
    var attribute=EnvironmentAttributes.INCREASED_FIRE_BURNOUT;
    if(attribute.defaultValue()||attribute.isFullResolutionBiomes())throw new AssertionError("increased_fire_burnout");
    for(var entry:FluidOracle.PROBE_LOOKUP.lookupOrThrow(Registries.DIMENSION_TYPE).listElements().toList())
      if(entry.value().attributes().contains(attribute))throw new AssertionError("a dimension burns out sooner "+entry.key());
    var biomes=new TreeSet<String>();
    for(var biome:FluidOracle.PROBE_LOOKUP.lookupOrThrow(Registries.BIOME).listElements().toList())
      if(biome.value().getAttributes().applyModifier(attribute,false))biomes.add(biome.key().identifier().toString());
    if(odds.size()<150||biomes.isEmpty())throw new AssertionError("thin facts: "+odds.size()+" blocks, "+biomes);
    var result=FluidOracle.stamped(Block.BLOCK_STATE_REGISTRY.size());result.remove("state_count");
    var names=new JsonArray();biomes.forEach(names::add);
    result.add("increased_burnout",names);result.add("odds",odds);
    Files.writeString(Path.of(out),new Gson().toJson(result)+"\n");
    System.out.println("PASS: "+odds.size()+" blocks burn; fire burns out sooner in "+biomes.size()+" biomes");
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
    @SafeVarargs final BlockState any(BlockState... states){return states[random.nextInt(states.length)];}
  }

  static BlockState state(Block block){return block.defaultBlockState();}
  static BlockState colored(String name){return state(BuiltInRegistries.BLOCK.getValue(net.minecraft.resources.Identifier.parse(name)));}

  /** A block a house or a wood is made of. */
  static BlockState fuel(Scene scene){
    boolean wet=scene.random.nextInt(8)==0;
    return switch(scene.random.nextInt(14)){
      case 0->state(Blocks.OAK_LOG).setValue(RotatedPillarBlock.AXIS,Direction.Axis.values()[scene.random.nextInt(3)]);
      case 1,2->state(Blocks.OAK_LEAVES).setValue(LeavesBlock.PERSISTENT,true);
      case 3->state(Blocks.SPRUCE_LEAVES).setValue(LeavesBlock.PERSISTENT,true).setValue(LeavesBlock.WATERLOGGED,wet);
      case 4->state(Blocks.OAK_FENCE).setValue(FenceBlock.WATERLOGGED,wet);
      case 5->colored("white_wool");
      case 6->state(Blocks.BOOKSHELF);
      case 7->state(Blocks.HAY_BLOCK);
      case 8->state(Blocks.OAK_SLAB).setValue(SlabBlock.TYPE,SlabType.DOUBLE);
      case 9->state(Blocks.COAL_BLOCK);
      case 10->state(Blocks.LECTERN);
      case 11->state(Blocks.TNT);
      case 12->state(Blocks.DRIED_KELP_BLOCK);
      default->state(Blocks.OAK_PLANKS);
    };
  }

  static void wood(Scene scene){
    for(int x=MIN_X;x<MAX_X;x++)for(int z=MIN_Z;z<MAX_Z;z++)
      if(scene.random.nextInt(3)==0)scene.put(x,FLOOR_Y+1,z,scene.any(state(Blocks.SHORT_GRASS),state(Blocks.FERN),state(Blocks.LEAF_LITTER),state(Blocks.DEAD_BUSH)));
    for(int i=0;i<4;i++){
      int x=MIN_X+2+scene.random.nextInt(12),z=MIN_Z+2+scene.random.nextInt(12),h=4+scene.random.nextInt(3);
      for(int dx=-2;dx<=2;dx++)for(int dz=-2;dz<=2;dz++)for(int y=h-2;y<=h+1;y++)
        if(Math.abs(dx)+Math.abs(dz)<4&&(y<h||Math.abs(dx)+Math.abs(dz)<2))
          scene.put(x+dx,FLOOR_Y+y,z+dz,state(Blocks.OAK_LEAVES).setValue(LeavesBlock.PERSISTENT,true));
      for(int y=1;y<h;y++)scene.put(x,FLOOR_Y+y,z,state(Blocks.OAK_LOG));
      if(scene.random.nextBoolean())scene.put(x+1,FLOOR_Y+1,z,state(Blocks.VINE).setValue(VineBlock.WEST,true));
    }
  }

  static void house(Scene scene){
    for(int i=0;i<340;i++)scene.put(scene.x(),FLOOR_Y+1+scene.random.nextInt(6),scene.z(),fuel(scene));
    for(int i=0;i<30;i++)scene.put(scene.x(),FLOOR_Y+1,scene.z(),colored("red_carpet"));
  }

  /** Obsidian frames across the section lines, some short of a block, with fuel around them. */
  static void portals(Scene scene){
    var obsidian=state(Blocks.OBSIDIAN);
    for(int i=0;i<3;i++){
      boolean alongX=scene.random.nextBoolean();int w=2+scene.random.nextInt(4),h=3+scene.random.nextInt(3);
      int x=alongX?MIN_X+2+scene.random.nextInt(9):MIN_X+2+scene.random.nextInt(12),z=MIN_Z+2+i*5-(alongX?0:1);
      int gap=scene.random.nextInt(4)==0?scene.random.nextInt(2*(w+h)):-1,n=0;
      for(int a=-1;a<=w;a++)for(int y=0;y<=h+1;y++){
        boolean side=a==-1||a==w,end=y==0||y==h+1;
        int px=alongX?x+a:x,pz=alongX?z:Math.min(z+a,MAX_Z+4);
        if(side&&end)continue;
        if(side||end){if(n++!=gap)scene.put(px,FLOOR_Y+y,pz,obsidian);}
        else scene.put(px,FLOOR_Y+y,pz,state(Blocks.AIR));
      }
      for(int k=0;k<14;k++){
        int px=x+scene.random.nextInt(5)-1,pz=z+(alongX?(scene.random.nextBoolean()?1:-1):scene.random.nextInt(5)-1),py=FLOOR_Y+1+scene.random.nextInt(4);
        if(scene.probe.cell(new BlockPos(px,py,pz)).isAir()&&(alongX||px!=x))scene.put(px,py,pz,scene.any(state(Blocks.OAK_PLANKS),state(Blocks.OAK_LEAVES).setValue(LeavesBlock.PERSISTENT,true)));
      }
      int fx=alongX?x+scene.random.nextInt(w):x,fz=alongX?z:z+scene.random.nextInt(w);
      if(scene.random.nextInt(3)==0)scene.act(20+scene.random.nextInt(200),"set",fx,FLOOR_Y+1+scene.random.nextInt(h),fz,Block.getId(state(Blocks.FIRE)));
    }
  }

  static void scenes(String out,int count,long seed)throws Exception{
    var probe=FluidOracle.probe(Probe.class,seed);var random=new Random(seed);probe.open=new int[(MAX_X-MIN_X+2*EDGE)*(MAX_Z-MIN_Z+2*EDGE)];
    Method tickBlock=ServerLevel.class.getDeclaredMethod("tickBlock",BlockPos.class,Block.class);tickBlock.setAccessible(true);
    Method tickFluid=ServerLevel.class.getDeclaredMethod("tickFluid",BlockPos.class,Fluid.class);tickFluid.setAccessible(true);
    // `tickBlock` hands blocks the level's own field, which the probe's hides.
    var levelRandom=Level.class.getDeclaredField("random");levelRandom.setAccessible(true);
    var biomeNames=List.of("plains","forest","jungle","swamp","mangrove_swamp","desert","snowy_plains","bamboo_jungle","mushroom_fields");
    var lookup=FluidOracle.PROBE_LOOKUP.lookupOrThrow(Registries.BIOME);
    var fire=state(Blocks.FIRE);var scenes=new JsonArray();
    int writes=0,fires=0,aged=0,soul=0,gone=0,burned=0,primed=0,portals=0,crossed=0;
    for(int s=0;s<count;s++){
      long levelSeed=random.nextLong(),zoomSeed=random.nextLong();probe.random=RandomSource.create(levelSeed);levelRandom.set(probe,probe.random);
      var scene=new Scene(random,probe);var world=List.of("overworld","overworld","overworld","the_nether","the_end").get(random.nextInt(5));
      probe.dimension=world.equals("overworld")?Level.OVERWORLD:world.equals("the_nether")?Level.NETHER:Level.END;
      probe.type=FluidOracle.PROBE_LOOKUP.lookupOrThrow(Registries.DIMENSION_TYPE).getOrThrow(ResourceKey.create(Registries.DIMENSION_TYPE,
        net.minecraft.resources.Identifier.parse("minecraft:"+world))).value();
      var names=List.of(biomeNames.get(random.nextInt(biomeNames.size())),biomeNames.get(random.nextInt(biomeNames.size())));
      var pair=names.stream().map(n->(Holder<Biome>)lookup.getOrThrow(ResourceKey.create(Registries.BIOME,net.minecraft.resources.Identifier.parse("minecraft:"+n)))).toList();
      var biomes=new BiomeManager((qx,qy,qz)->pair.get(qx<128>>2?0:1),zoomSeed);probe.biomes=biomes;
      var burnout=EnvironmentAttributes.INCREASED_FIRE_BURNOUT;
      probe.attributes=EnvironmentAttributeSystem.builder().addConstantLayer(probe.type.attributes()).addPositionalLayer(burnout,
        (base,pos,weights)->biomes.getNoiseBiomeAtPosition(pos.x,pos.y,pos.z).value().getAttributes().applyModifier(burnout,base)).build();
      probe.time=0;probe.subTick=0;probe.entityIds=0;probe.rules=new GameRules(FeatureFlags.DEFAULT_FLAGS);
      boolean explodes=random.nextInt(6)!=0;probe.rules.set(GameRules.TNT_EXPLODES,explodes,null);
      probe.difficulty=Difficulty.values()[random.nextInt(4)];
      // Mostly everywhere; else near a player beside the scene, so that a part of it stays still.
      probe.radius=random.nextInt(5)==0?8+random.nextInt(12):-1;probe.player=new Vec3(MIN_X+random.nextDouble()*4,FLOOR_Y+1,MIN_Z+random.nextDouble()*16);
      boolean rainy=world.equals("overworld")&&random.nextInt(2)==0;probe.raining=rainy&&random.nextBoolean();boolean rain=probe.raining;
      if(rainy)for(int i=0;i<2;i++){scene.act(60+i*240+random.nextInt(200),"rain",rain?0:1);rain=!rain;}
      rain=probe.raining;
      probe.blockTicks=new LevelTicks<>(p->true);probe.fluidTicks=new LevelTicks<>(p->true);
      for(int cx=(MIN_X-EDGE)>>4;cx<=(MAX_X+EDGE)>>4;cx++)for(int cz=(MIN_Z-EDGE)>>4;cz<=(MAX_Z+EDGE)>>4;cz++){
        probe.blockTicks.addContainer(new net.minecraft.world.level.ChunkPos(cx,cz),new LevelChunkTicks<>());
        probe.fluidTicks.addContainer(new net.minecraft.world.level.ChunkPos(cx,cz),new LevelChunkTicks<>());
      }
      probe.cells=new HashMap<>();
      BlockState[] ground=switch(random.nextInt(4)){
        case 0->new BlockState[]{state(Blocks.NETHERRACK),state(Blocks.MAGMA_BLOCK),state(Blocks.STONE),state(Blocks.SOUL_SAND)};
        case 1->new BlockState[]{state(Blocks.OAK_PLANKS),state(Blocks.STONE)};
        case 2->new BlockState[]{state(Blocks.BEDROCK),state(Blocks.NETHERRACK),state(Blocks.STONE)};
        default->new BlockState[]{state(Blocks.STONE)};
      };
      int kind=s%5;
      if(kind==0)ground=new BlockState[]{state(Blocks.GRASS_BLOCK)};
      boolean holes=kind!=0&&random.nextInt(3)==0;
      for(int x=MIN_X-EDGE;x<MAX_X+EDGE;x++)for(int z=MIN_Z-EDGE;z<MAX_Z+EDGE;z++){
        boolean inside=x>=MIN_X&&x<MAX_X&&z>=MIN_Z&&z<MAX_Z;
        scene.put(x,FLOOR_Y-1,z,state(Blocks.STONE));
        if(!inside||!holes||random.nextInt(6)!=0)scene.put(x,FLOOR_Y,z,inside?scene.any(ground):state(Blocks.STONE));
      }
      switch(kind){
        case 0->wood(scene);
        case 1,2->house(scene);
        case 3->portals(scene);
        default->{
          house(scene);
          for(int i=0;i<3;i++){int x=MIN_X+1+random.nextInt(14),z=MIN_Z+1+random.nextInt(14);scene.put(x,FLOOR_Y+1,z,state(Blocks.LAVA));scene.put(x,FLOOR_Y,z,state(Blocks.STONE));}
          for(int t=0;t<TICKS;t++)if(random.nextInt(3)==0)scene.act(t,"random",MIN_X,FLOOR_Y,MIN_Z);
        }
      }
      // A roof over a part of it: what is below stays dry.
      if(random.nextBoolean())for(int x=MIN_X;x<MIN_X+9;x++)for(int z=MIN_Z;z<MAX_Z;z++)scene.put(x,FLOOR_Y+9,z,random.nextInt(9)==0?state(Blocks.GLASS):state(Blocks.STONE));
      // Fires over the first 200 ticks, in empty cells.
      for(int i=0;i<12;i++){
        int x=scene.x(),z=scene.z();int y=FLOOR_Y+1;
        while(y<FLOOR_Y+7&&!probe.cell(new BlockPos(x,y,z)).isAir())y++;
        scene.act(i<4?1:random.nextInt(200),"set",x,y,z,Block.getId(probe.cell(new BlockPos(x,y-1,z)).is(Blocks.SOUL_SAND)?state(Blocks.SOUL_FIRE):fire));
      }
      for(int i=0;i<6;i++)scene.act(random.nextInt(TICKS),"set",scene.x(),FLOOR_Y+1+random.nextInt(5),scene.z(),Block.getId(random.nextBoolean()?fuel(scene):state(Blocks.AIR)));
      var steps=new JsonArray();var last=new HashMap<>(probe.cells);probe.relight(last.keySet());
      for(int t=0;t<TICKS;t++){
        probe.time=t;probe.writes=new JsonArray();probe.events=new JsonArray();
        var now=scene.actions.getOrDefault(t,List.of());
        for(var action:now){
          switch(action.get(0).getAsString()){
            case "set"->probe.setBlock(new BlockPos(action.get(1).getAsInt(),action.get(2).getAsInt(),action.get(3).getAsInt()),Block.stateById(action.get(4).getAsInt()),Block.UPDATE_ALL);
            case "rain"->probe.raining=action.get(1).getAsInt()==1;
            default->{
              var lava=new ArrayList<BlockPos>();
              for(var entry:probe.cells.entrySet())if(entry.getValue().is(Blocks.LAVA))lava.add(entry.getKey());
              lava.sort(Comparator.naturalOrder());
              if(!lava.isEmpty()){
                var pos=lava.get(random.nextInt(lava.size()));
                action.set(1,new JsonPrimitive(pos.getX()));action.set(2,new JsonPrimitive(pos.getY()));action.set(3,new JsonPrimitive(pos.getZ()));
                var state=probe.cell(pos);var fluid=state.getFluidState();
                state.randomTick(probe,pos,probe.random);fluid.randomTick(probe,pos,probe.random);
              }
            }
          }
        }
        probe.blockTicks.tick(t,65536,(pos,block)->FluidOracle.invoke(tickBlock,probe,pos,block));
        probe.fluidTicks.tick(t,65536,(pos,fluid)->FluidOracle.invoke(tickFluid,probe,pos,fluid));
        boolean west=false,east=false;var changed=new HashSet<BlockPos>();
        for(var w:probe.writes){
          var row=w.getAsJsonArray();var pos=new BlockPos(row.get(0).getAsInt(),row.get(1).getAsInt(),row.get(2).getAsInt());
          var written=Block.stateById(row.get(3).getAsInt());var old=last.getOrDefault(pos,state(Blocks.AIR));changed.add(pos);
          if(written.is(Blocks.FIRE)){if(old.is(Blocks.FIRE))aged++;else{fires++;if(pos.getX()<128)west=true;else east=true;}if(!old.isAir()&&!old.is(Blocks.FIRE))burned++;}
          if(written.is(Blocks.SOUL_FIRE))soul++;
          if(written.is(Blocks.NETHER_PORTAL))portals++;
          if(written.isAir())if(old.is(Blocks.FIRE))gone++;else burned++;
        }
        for(var pos:changed)last.put(pos,probe.cell(pos));probe.relight(changed);
        if(west&&east)crossed++;
        for(var e:probe.events)if(e.getAsJsonArray().get(3).getAsInt()==-1)primed++;
        writes+=probe.writes.size();
        if(!now.isEmpty()||!probe.writes.isEmpty()||!probe.events.isEmpty()){
          var step=new JsonObject();step.addProperty("t",t);var acts=new JsonArray();now.forEach(acts::add);step.add("actions",acts);
          step.add("items",new JsonArray());step.add("writes",probe.writes);step.add("events",probe.events);steps.add(step);
        }
      }
      var row=new JsonObject();row.addProperty("seed",levelSeed);row.addProperty("zoom_seed",zoomSeed);row.addProperty("dimension","minecraft:"+world);
      row.addProperty("difficulty",probe.difficulty.getId());row.addProperty("raining",rain);row.addProperty("tnt_explodes",explodes);
      row.addProperty("radius",probe.radius);var player=new JsonArray();player.add(probe.player.x);player.add(probe.player.y);player.add(probe.player.z);row.add("player",player);
      var biomeRow=new JsonArray();names.forEach(n->biomeRow.add("minecraft:"+n));row.add("biomes",biomeRow);
      row.addProperty("water_conversion",true);row.addProperty("lava_conversion",false);row.addProperty("fire_spread",true);
      row.add("cells",scene.cells);row.add("steps",steps);scenes.add(row);
    }
    var result=new JsonObject();result.addProperty("ticks",TICKS);result.add("scenes",scenes);
    Files.writeString(Path.of(out),new Gson().toJson(result)+"\n");
    if(fires<8000||aged<12000||gone<4000||burned<5000||primed<150||portals<60||crossed<600||soul<60)
      throw new AssertionError("thin scenes: fires "+fires+", aged "+aged+", gone "+gone+", burned "+burned+", primed "+primed+", portal blocks "+portals+", both sides "+crossed+", soul "+soul);
    System.out.println("PASS: "+count+" fires of "+TICKS+" ticks; "+writes+" writes: "+fires+" cells caught fire, "+aged+" aged, "+gone+" went out, "
      +burned+" blocks burned away, "+primed+" TNT primed, "+portals+" portal blocks, "+soul+" soul fires; "+crossed+" ticks set fire on both sides of a section line");
  }
}
