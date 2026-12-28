import com.google.gson.*;
import java.lang.reflect.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.*;
import net.minecraft.core.particles.ParticleOptions;
import net.minecraft.core.particles.TrailParticleOption;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.core.registries.Registries;
import net.minecraft.resources.Identifier;
import net.minecraft.resources.ResourceKey;
import net.minecraft.server.level.ServerLevel;
import net.minecraft.sounds.SoundEvent;
import net.minecraft.sounds.SoundSource;
import net.minecraft.util.RandomSource;
import net.minecraft.util.TriState;
import net.minecraft.world.Difficulty;
import net.minecraft.world.attribute.EnvironmentAttributes;
import net.minecraft.world.attribute.EnvironmentAttributeSystem;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.item.FallingBlockEntity;
import net.minecraft.world.flag.FeatureFlags;
import net.minecraft.world.level.ChunkPos;
import net.minecraft.world.level.Level;
import net.minecraft.world.level.biome.Biome;
import net.minecraft.world.level.biome.BiomeManager;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.block.state.properties.*;
import net.minecraft.world.level.blockscan.*;
import net.minecraft.world.level.gamerules.GameRules;
import net.minecraft.world.level.lighting.LightEngine;
import net.minecraft.world.level.material.Fluid;
import net.minecraft.world.phys.*;
import net.minecraft.world.phys.shapes.Shapes;
import net.minecraft.world.ticks.LevelChunkTicks;
import net.minecraft.world.ticks.LevelTicks;

/**
 * What grows, weathers, decays and falls in the wild (VMC-031d), from the pinned version, over
 * StormOracle's probe level (its scheduled ticks, biomes and block light), whose sky light spreads
 * under roofs as `SkyLightEngine` spreads it. The kinds of scene, across chunk and section lines:
 * woods whose logs are cut, copper of every shape beside redstone (bulbs, heads and big dripleaves
 * among it), gardens of mushrooms, vines and chorus, caves of dripstone and sulfur over cauldrons and mud,
 * shores with sponges, scaffolding and suspicious sand, meadows of eyeblossoms, and pale oaks
 * with creaking hearts (VMC-043m4), whose block entities look at them and let resin out, and
 * icicles over brittle ice (VMC-110).
 *
 * Each game tick applies its actions (a set cell, random ticks of cells that tick randomly, the
 * hour eyeblossoms turn, a projectile's hit on a dripleaf, an entity standing on one or stepping on brittle ice), then runs
 * the due block and fluid ticks. Per tick the cell writes in order and the events: level events, -2
 * mud that dried under what stands on it, -5 a block that fell (its state, and above it the damage
 * a block fallen, 255 for one that leaves no item), -6 a sound, -7 an eyeblossom's trail.
 *
 * Usage: WildOracle OUT [SCENES [SEED]]
 */
public class WildOracle {
  static final int MIN_X=120,MAX_X=136,MIN_Z=-8,MAX_Z=8,EDGE=24,HEIGHT=16,FLOOR=60,TICKS=300,KINDS=8;

  static class Probe extends StormOracle.Probe {
    TriState blossoms;Map<BlockPos,Integer> sky;List<FallingBlockEntity> fallen;
    Probe(){super();}
    @Override public void playSound(Entity except,BlockPos pos,SoundEvent sound,SoundSource source,float volume,float pitch){
      events.add(FluidOracle.row(pos,-6,BuiltInRegistries.SOUND_EVENT.getId(sound)));
    }
    @Override public <T extends ParticleOptions> int sendParticles(T particle,double x,double y,double z,int count,double dx,double dy,double dz,double speed){
      if(particle instanceof TrailParticleOption trail)events.add(FluidOracle.row(BlockPos.containing(x,y,z),-7,trail.color()==16545810?1:0));
      return 0;
    }
    @Override public boolean addFreshEntity(Entity entity){fallen.add((FallingBlockEntity)entity);return true;}
    @Override public List<Entity> getEntities(Entity except,AABB box,java.util.function.Predicate<? super Entity> filter){
      if(except==null)events.add(FluidOracle.row(BlockPos.containing(box.minX,box.minY,box.minZ),-2,0));
      return List.of();
    }
    @Override public int getRawBrightness(BlockPos pos,int darkening){return Math.max(sky.getOrDefault(pos,pos.getY()>FLOOR+HEIGHT?15:0)-darkening,light.getOrDefault(pos,0));}
    @Override public OrderedBlockMatcher findBlocksInManhattan(BlockPos origin,int range){return new Ordered(this,BlockPos.withinManhattan(origin,range));}
    @Override public BlockMatcher findBlocksIn(BlockPos from,BlockPos to){return new Box(this,from,to);}
    @Override void relight(Collection<BlockPos> written){
      if(written.isEmpty())return;
      super.relight(written);
      sky=new HashMap<>();var queue=new ArrayDeque<BlockPos>();
      for(int x=MIN_X-EDGE;x<MAX_X+EDGE;x++)for(int z=MIN_Z-EDGE;z<MAX_Z+EDGE;z++){
        int low=open[column(new BlockPos(x,0,z))];
        for(int y=FLOOR+HEIGHT;y>=low;y--)sky.put(new BlockPos(x,y,z),15);
      }
      for(var entry:List.copyOf(sky.keySet()))for(var d:Direction.Plane.HORIZONTAL)if(!sky.containsKey(entry.relative(d))){queue.add(entry);break;}
      for(var entry:List.copyOf(sky.keySet()))if(!sky.containsKey(entry.below()))queue.add(entry);
      while(!queue.isEmpty()){
        var from=queue.poll();int level=sky.get(from);var state=cell(from);
        for(var direction:Direction.values()){
          var to=from.relative(direction);if(to.getY()>FLOOR+HEIGHT||to.getY()<FLOOR-1||to.getX()<MIN_X-EDGE||to.getX()>=MAX_X+EDGE||to.getZ()<MIN_Z-EDGE||to.getZ()>=MAX_Z+EDGE)continue;
          var into=cell(to);int next=level-Math.max(1,into.getLightDampening());
          if(next<=sky.getOrDefault(to,0))continue;
          if(Shapes.faceShapeOccludes(LightEngine.getOcclusionShape(state,direction),LightEngine.getOcclusionShape(into,direction.getOpposite())))continue;
          sky.put(to,next);queue.add(to);
        }
      }
    }
  }

  /** The scans over the probe's cells, which it holds in no chunk sections. */
  static class Ordered extends OrderedBlockMatcher {
    Iterable<BlockPos> cells;
    Ordered(ServerLevel level,Iterable<BlockPos> cells){super(level,cells);this.cells=cells;}
    @Override public OrderedBlockMatcher filterPos(java.util.function.Predicate<? super BlockPos> test){cells=com.google.common.collect.Iterables.filter(cells,test::test);return this;}
    @Override public boolean forEachUntil(BlockStateConsumer consumer){return scan(level,cells,statePredicate,consumer);}
    @Override public void forEach(java.util.function.BiConsumer<BlockPos,BlockState> consumer){forEachUntil((p,s)->{consumer.accept(p,s);return net.minecraft.util.Continuation.CONTINUE;});}
  }
  static class Box extends BlockMatcher {
    final List<BlockPos> cells=new ArrayList<>();
    /** `BlockScanUtils.sectionBasedScan`'s order. */
    Box(ServerLevel level,BlockPos from,BlockPos to){
      super(level);
      for(int sx=from.getX()>>4;sx<=to.getX()>>4;sx++)for(int sz=from.getZ()>>4;sz<=to.getZ()>>4;sz++)for(int sy=from.getY()>>4;sy<=to.getY()>>4;sy++)
        for(int y=Math.max(from.getY(),sy<<4);y<=Math.min(to.getY(),(sy<<4)+15);y++)for(int z=Math.max(from.getZ(),sz<<4);z<=Math.min(to.getZ(),(sz<<4)+15);z++)
          for(int x=Math.max(from.getX(),sx<<4);x<=Math.min(to.getX(),(sx<<4)+15);x++)cells.add(new BlockPos(x,y,z));
    }
    int count(java.util.function.Predicate<BlockState> test){int n=0;for(var p:cells)if(test.test(level.getBlockState(p)))n++;return n;}
    @Override public boolean atLeastMatched(int n){return count(statePredicate)>=n;}
    @Override protected boolean anyMatched(java.util.function.Predicate<BlockState> test){return count(test)>0;}
    @Override public boolean forEachUntil(BlockStateConsumer consumer){return scan(level,cells,statePredicate,consumer);}
    @Override public void forEach(java.util.function.BiConsumer<BlockPos,BlockState> consumer){forEachUntil((p,s)->{consumer.accept(p,s);return net.minecraft.util.Continuation.CONTINUE;});}
  }
  static boolean scan(net.minecraft.world.level.LevelReader level,Iterable<BlockPos> cells,java.util.function.Predicate<BlockState> test,BlockStateConsumer consumer){
    for(var pos:cells){var state=level.getBlockState(pos);if(test.test(state)&&consumer.apply(pos,state).shouldAbort())return true;}
    return false;
  }

  static final class Scene {
    final Random random;final Probe probe;final LinkedHashMap<BlockPos,BlockState> cells=new LinkedHashMap<>();
    final TreeMap<Integer,List<JsonArray>> actions=new TreeMap<>();
    Scene(Random random,Probe probe){this.random=random;this.probe=probe;}
    void put(int x,int y,int z,BlockState state){put(new BlockPos(x,y,z),state);}
    void put(BlockPos pos,BlockState state){probe.cells.put(pos,state);cells.put(pos,state);}
    boolean free(int x,int y,int z){return probe.cell(new BlockPos(x,y,z)).isAir();}
    void act(int t,String kind,int... values){
      var row=new JsonArray();row.add(kind);for(int v:values)row.add(v);
      actions.computeIfAbsent(t,k->new ArrayList<>()).add(row);
    }
    void set(int t,BlockPos pos,BlockState state){act(t,"set",pos.getX(),pos.getY(),pos.getZ(),Block.getId(state));}
    int x(){return MIN_X+1+random.nextInt(MAX_X-MIN_X-2);}
    int z(){return MIN_Z+1+random.nextInt(MAX_Z-MIN_Z-2);}
    boolean one(int in){return random.nextInt(in)==0;}
    BlockState any(BlockState... states){return states[random.nextInt(states.length)];}
    BlockState any(Block... blocks){return state(blocks[random.nextInt(blocks.length)]);}
    Direction side(){return Direction.Plane.HORIZONTAL.getRandomDirection(RandomSource.create(random.nextLong()));}
  }
  static BlockState state(Block block){return block.defaultBlockState();}
  static BlockState named(String name){return StormOracle.named(name);}

  /** Trees, their leaves at their distances, whose logs are cut (or a leaf's own hold set beside it). */
  static void wood(Scene s)throws Exception{
    var distance=LeavesBlock.class.getDeclaredMethod("updateDistance",BlockState.class,net.minecraft.world.level.LevelAccessor.class,BlockPos.class);distance.setAccessible(true);
    var leaves=new ArrayList<BlockPos>();var logs=new ArrayList<BlockPos>();
    for(int i=0;i<5;i++){
      int x=MIN_X+2+s.random.nextInt(12),z=MIN_Z+2+s.random.nextInt(12),h=4+s.random.nextInt(3);
      var leaf=s.any(Blocks.OAK_LEAVES,Blocks.SPRUCE_LEAVES,Blocks.CHERRY_LEAVES,Blocks.MANGROVE_LEAVES,Blocks.FLOWERING_AZALEA_LEAVES);
      for(int dx=-3;dx<=3;dx++)for(int dz=-3;dz<=3;dz++)for(int y=h-2;y<=h+1;y++)
        if(Math.abs(dx)+Math.abs(dz)<5&&(y<h||Math.abs(dx)+Math.abs(dz)<2)&&!s.one(7)&&s.free(x+dx,FLOOR+y,z+dz)){
          var pos=new BlockPos(x+dx,FLOOR+y,z+dz);leaves.add(pos);
          s.put(pos,leaf.setValue(LeavesBlock.PERSISTENT,s.one(12)).setValue(LeavesBlock.WATERLOGGED,s.one(30)));
        }
      for(int y=1;y<h;y++){var pos=new BlockPos(x,FLOOR+y,z);logs.add(pos);s.put(pos,s.any(Blocks.OAK_LOG,Blocks.STRIPPED_OAK_LOG,Blocks.OAK_WOOD));}
    }
    leaves.removeAll(logs);
    for(int i=0;i<7;i++)for(var pos:leaves)s.put(pos,(BlockState)distance.invoke(null,s.probe.cell(pos),s.probe,pos));
    int cut=20;for(var pos:logs)if(!s.one(5))s.set(cut+=s.random.nextInt(4),pos,state(Blocks.AIR));
    for(int i=0;i<6;i++){var pos=leaves.get(s.random.nextInt(leaves.size()));s.set(s.random.nextInt(TICKS),pos,s.any(Blocks.OAK_LOG,Blocks.AIR,Blocks.OAK_LEAVES,Blocks.MANGROVE_LEAVES));}
  }

  static BlockState weathering(Scene s){
    var r=s.random;var age=StormOracle.AGES[r.nextInt(4)];var wax=s.one(5)?"waxed_":"";var block=age.isEmpty()?"copper_block":age+"copper";
    var out=switch(r.nextInt(14)){
      case 0->named(wax+age+"cut_copper_slab").setValue(SlabBlock.TYPE,SlabType.values()[r.nextInt(3)]);
      case 1->named(wax+age+"cut_copper_stairs").setValue(StairBlock.FACING,s.side());
      case 2->named(wax+age+"copper_grate");
      case 3->named(wax+age+"copper_trapdoor").setValue(TrapDoorBlock.FACING,s.side());
      case 4->named(wax+age+"copper_lantern");
      case 5->named(wax+age+"copper_chain").setValue(ChainBlock.AXIS,Direction.Axis.values()[r.nextInt(3)]);
      case 6->named(wax+age+"copper_bars");
      case 7->named(wax+age+"lightning_rod");
      case 8->named(wax+age+"copper_golem_statue");
      case 9->named(wax+age+"chiseled_copper");
      case 10,11->named(wax+age+"copper_bulb").setValue(CopperBulbBlock.LIT,r.nextBoolean());
      case 12->named(wax+age+"cut_copper");
      default->named(wax+block);
    };
    return out;
  }
  static void copper(Scene s){
    for(int i=0;i<420;i++)s.put(s.x(),FLOOR+1+s.random.nextInt(3),s.z(),weathering(s));
    for(int i=0;i<8;i++){
      var age=StormOracle.AGES[s.random.nextInt(3)];var door=named(age+"copper_door").setValue(DoorBlock.FACING,s.side());int x=s.x(),z=s.z();
      s.put(x,FLOOR+1,z,door);s.put(x,FLOOR+2,z,door.setValue(DoorBlock.HALF,DoubleBlockHalf.UPPER));
    }
    var leaves=new ArrayList<BlockPos>();
    for(int i=0;i<12;i++){var pos=new BlockPos(s.x(),FLOOR+1,s.z());s.put(pos,state(Blocks.BIG_DRIPLEAF).setValue(BigDripleafBlock.FACING,s.side()));s.put(pos.below(),state(Blocks.CLAY));s.put(pos.above(),state(Blocks.AIR));leaves.add(pos);}
    for(int i=0;i<14;i++)s.put(s.x(),FLOOR+4,s.z(),s.any(state(Blocks.SKELETON_SKULL),state(Blocks.PLAYER_HEAD),state(Blocks.DRAGON_WALL_HEAD),state(Blocks.PIGLIN_WALL_HEAD)));
    for(int i=0;i<60;i++){
      var pos=new BlockPos(s.x(),FLOOR+1+s.random.nextInt(4),s.z());int t=s.random.nextInt(TICKS-40);
      s.set(t,pos,state(Blocks.REDSTONE_BLOCK));s.set(t+4+s.random.nextInt(30),pos,s.one(3)?weathering(s):state(Blocks.AIR));
    }
    for(int i=0;i<40;i++){var pos=leaves.get(s.random.nextInt(leaves.size()));s.act(s.random.nextInt(TICKS),s.one(3)?"hit":"stand",pos.getX(),pos.getY(),pos.getZ());}
  }

  static void garden(Scene s){
    for(int x=MIN_X;x<MAX_X;x++)for(int z=MIN_Z;z<MAX_Z;z++)s.put(x,FLOOR,z,x<MIN_X+9?s.any(Blocks.DIRT,Blocks.MYCELIUM,Blocks.STONE,Blocks.PODZOL,Blocks.GRASS_BLOCK,Blocks.GLASS):s.any(Blocks.END_STONE,Blocks.END_STONE,Blocks.STONE));
    // A roof at two heights over the mushrooms, and a lamp now and then.
    for(int x=MIN_X-2;x<MIN_X+9;x++)for(int z=MIN_Z-2;z<MAX_Z-3;z++)if(!s.one(40))s.put(x,FLOOR+(z<0?3:5),z,state(Blocks.STONE));
    for(int i=0;i<3;i++)s.put(s.x(),FLOOR+1,s.z(),s.any(Blocks.TORCH,Blocks.GLOWSTONE));
    for(int i=0;i<9;i++){int x=MIN_X+s.random.nextInt(9),z=s.z();if(s.free(x,FLOOR+1,z))s.put(x,FLOOR+1,z,s.any(Blocks.RED_MUSHROOM,Blocks.BROWN_MUSHROOM));}
    for(int i=0;i<16;i++)s.put(s.x(),FLOOR+1+s.random.nextInt(6),s.z(),s.any(Blocks.STONE,Blocks.OAK_PLANKS,Blocks.OAK_LOG,Blocks.GLASS,Blocks.OAK_SLAB));
    for(int i=0;i<40;i++){
      var wall=new BlockPos(s.x(),FLOOR+1+s.random.nextInt(6),s.z());var d=s.side();var at=wall.relative(d);
      if(!s.probe.cell(wall).isAir()&&s.probe.cell(at).isAir())s.put(at,state(Blocks.VINE).setValue(VineBlock.getPropertyForFace(d.getOpposite()),true));
    }
    for(int i=0;i<9;i++){
      int x=MIN_X+9+s.random.nextInt(6),z=s.z();
      if(s.probe.cell(new BlockPos(x,FLOOR,z)).is(Blocks.END_STONE)&&s.free(x,FLOOR+1,z)&&s.free(x,FLOOR+2,z))s.put(x,FLOOR+1,z,state(Blocks.CHORUS_FLOWER).setValue(ChorusFlowerBlock.AGE,s.random.nextInt(4)));
      s.set(100+s.random.nextInt(TICKS-100),new BlockPos(x,FLOOR+(s.one(2)?1:0),z),state(Blocks.AIR));
    }
    for(int i=0;i<10;i++)s.set(s.random.nextInt(TICKS),new BlockPos(s.x(),FLOOR+1+s.random.nextInt(5),s.z()),s.any(Blocks.STONE,Blocks.AIR));
  }

  static void spike(Scene s,Block block,BlockPos root,Direction tip,int length){
    for(int i=0;i<length;i++){
      var pos=root.relative(tip,i);if(!s.probe.cell(pos).isAir())return;
      var thick=i==length-1?SpeleothemThickness.TIP:i==length-2?SpeleothemThickness.FRUSTUM:i==0?SpeleothemThickness.BASE:SpeleothemThickness.MIDDLE;
      s.put(pos,state(block).setValue(SpeleothemBlock.TIP_DIRECTION,tip).setValue(SpeleothemBlock.THICKNESS,thick));
    }
  }
  static void cave(Scene s){
    int top=FLOOR+4+s.random.nextInt(6);var roots=new ArrayList<BlockPos>();
    for(int x=MIN_X;x<MAX_X;x++)for(int z=MIN_Z;z<MAX_Z;z++){
      boolean rim=x==MIN_X||x==MAX_X-1||z==MIN_Z||z==MAX_Z-1;
      s.put(x,top,z,rim?state(Blocks.STONE):s.any(Blocks.DRIPSTONE_BLOCK,Blocks.DRIPSTONE_BLOCK,Blocks.DRIPSTONE_BLOCK,Blocks.SULFUR,Blocks.STONE));
      s.put(x,top+1,z,rim?state(Blocks.STONE):s.any(Blocks.WATER,Blocks.WATER,Blocks.WATER,Blocks.LAVA_CAULDRON,Blocks.MUD,Blocks.MUD,Blocks.STONE));
      if(!rim&&s.one(12))s.put(x,top+1,z,state(Blocks.LAVA));
      s.put(x,FLOOR,z,s.any(Blocks.STONE,Blocks.DRIPSTONE_BLOCK,Blocks.SMOOTH_STONE));
    }
    for(int i=0;i<90;i++){
      var root=new BlockPos(s.x(),top-1,s.z());var above=s.probe.cell(root.above());
      if(above.is(Blocks.SULFUR))spike(s,Blocks.SULFUR_SPIKE,root,Direction.DOWN,1+s.random.nextInt(2));
      else spike(s,Blocks.POINTED_DRIPSTONE,root,Direction.DOWN,1+s.random.nextInt(Math.min(5,top-FLOOR-2)));
      roots.add(root);
    }
    for(int i=0;i<26;i++)spike(s,s.one(3)?Blocks.SULFUR_SPIKE:Blocks.POINTED_DRIPSTONE,new BlockPos(s.x(),FLOOR+1,s.z()),Direction.UP,1+s.random.nextInt(3));
    for(int i=0;i<70;i++){
      var root=roots.get(s.random.nextInt(roots.size()));
      if(s.free(root.getX(),FLOOR+1,root.getZ()))s.put(root.getX(),FLOOR+1,root.getZ(),s.any(state(Blocks.CAULDRON),state(Blocks.CAULDRON),state(Blocks.WATER_CAULDRON),state(Blocks.OAK_SLAB)));
    }
    // Wet sponges dry in the Nether, one among water as long as it finds any (VMC-097j).
    for(int i=0;i<4;i++)s.set(20+i*30,new BlockPos(MIN_X+3+i*3,i%2==0?FLOOR:top+1,MIN_Z+4+i*2),state(Blocks.WET_SPONGE));
    // Holds that go, late enough for the drips and the growth before.
    for(int i=0;i<12;i++){var root=roots.get(s.random.nextInt(roots.size()));s.set(120+s.random.nextInt(TICKS-120),s.one(3)?root:root.above(),state(Blocks.STONE_BRICK_WALL));}
    for(int i=0;i<6;i++)s.set(s.random.nextInt(TICKS),new BlockPos(s.x(),FLOOR,s.z()),state(Blocks.GLASS_PANE));
  }

  static void shore(Scene s){
    for(int x=MIN_X;x<MAX_X;x++)for(int z=MIN_Z;z<MAX_Z;z++)if(x<MIN_X+10)for(int y=1;y<=2;y++){
      boolean rim=x==MIN_X||x==MIN_X+9||z==MIN_Z||z==MAX_Z-1;
      s.put(x,FLOOR+y,z,rim?state(Blocks.STONE):y==1&&s.one(6)?s.any(state(Blocks.SEAGRASS),state(Blocks.OAK_SLAB).setValue(SlabBlock.WATERLOGGED,true),state(Blocks.OAK_FENCE).setValue(FenceBlock.WATERLOGGED,true),state(Blocks.STONE)):state(Blocks.WATER));
    }
    for(int i=0;i<5;i++)s.set(5+i*45+s.random.nextInt(30),new BlockPos(MIN_X+1+s.random.nextInt(8),FLOOR+1+s.random.nextInt(2),s.z()),state(Blocks.SPONGE));
    // Towers and arms of scaffolding, whose feet or middles go.
    for(int i=0;i<4;i++){
      int x=MIN_X+11+s.random.nextInt(4),z=MIN_Z+1+s.random.nextInt(14),h=2+s.random.nextInt(5);var d=s.side();
      for(int y=1;y<=h;y++)s.set(1+y,new BlockPos(x,FLOOR+y,z),state(Blocks.SCAFFOLDING).setValue(ScaffoldingBlock.DISTANCE,0));
      for(int a=1;a<=6+s.random.nextInt(3);a++)s.set(20+a*3,new BlockPos(x,FLOOR+h,z).relative(d,a),state(Blocks.SCAFFOLDING).setValue(ScaffoldingBlock.DISTANCE,Math.min(a,7)).setValue(ScaffoldingBlock.BOTTOM,true));
      s.set(80+s.random.nextInt(150),new BlockPos(x,FLOOR+1+s.random.nextInt(h),z),state(Blocks.AIR));
    }
    for(int i=0;i<24;i++){
      int x=MIN_X+10+s.random.nextInt(5),z=s.z(),y=FLOOR+8+s.random.nextInt(3);var hold=new BlockPos(x,y,z);
      s.put(hold,state(Blocks.STONE));s.put(hold.above(),s.any(Blocks.SUSPICIOUS_SAND,Blocks.SUSPICIOUS_GRAVEL));
      if(s.one(2))s.set(s.random.nextInt(TICKS-10),hold,state(Blocks.AIR));
    }
  }

  static void meadow(Scene s){
    var pots=new Block[]{Blocks.POTTED_OPEN_EYEBLOSSOM,Blocks.POTTED_CLOSED_EYEBLOSSOM};boolean open=s.random.nextBoolean();
    for(int x=MIN_X;x<MAX_X;x++)for(int z=MIN_Z;z<MAX_Z;z++){
      int y=FLOOR+(s.one(5)?1:0);s.put(x,y,z,s.any(Blocks.GRASS_BLOCK,Blocks.PALE_MOSS_BLOCK));
      if(s.one(3))s.put(x,y+1,z,state(s.one(9)==open?Blocks.CLOSED_EYEBLOSSOM:Blocks.OPEN_EYEBLOSSOM));
      else if(s.one(12))s.put(x,y+1,z,s.any(pots));
    }
    for(int i=0;i<4;i++)s.act(i*75+s.random.nextInt(40),"blossoms",s.random.nextInt(4)==0?2:i%2);
    for(int i=0;i<10;i++)s.set(s.random.nextInt(TICKS),new BlockPos(s.x(),FLOOR,s.z()),state(Blocks.STONE));
  }

  /** Pale oak trunks and stray logs around hearts, whose logs come and go; water and clumps are about. */
  static void hearts(Scene s){
    var logs=new Block[]{Blocks.PALE_OAK_LOG,Blocks.PALE_OAK_LOG,Blocks.PALE_OAK_WOOD,Blocks.STRIPPED_PALE_OAK_LOG,Blocks.OAK_LOG};
    var axes=Direction.Axis.values();var hearts=new ArrayList<BlockPos>();
    for(int i=0;i<9;i++){
      var heart=new BlockPos(s.x(),FLOOR+3+s.random.nextInt(4),s.z());var axis=axes[s.random.nextInt(3)];hearts.add(heart);
      s.put(heart,state(Blocks.CREAKING_HEART).setValue(CreakingHeartBlock.AXIS,axis).setValue(CreakingHeartBlock.NATURAL,s.one(2)).setValue(CreakingHeartBlock.STATE,CreakingHeartState.values()[s.random.nextInt(3)]));
      for(int a=-2;a<=2;a++)if(a!=0&&!s.one(9))s.put(heart.relative(axis,a),s.any(logs).setValue(RotatedPillarBlock.AXIS,s.one(9)?axes[s.random.nextInt(3)]:axis));
      for(int k=0;k<4;k++){
        var at=heart.offset(s.random.nextInt(5)-2,s.random.nextInt(5)-2,s.random.nextInt(5)-2);
        if(s.probe.cell(at).isAir())s.put(at,s.any(state(Blocks.PALE_OAK_LOG),state(Blocks.WATER),state(Blocks.STONE),state(Blocks.PALE_OAK_WOOD)));
      }
    }
    for(int i=0;i<6;i++)s.act(i*50+s.random.nextInt(30),"blossoms",s.random.nextInt(5)==0?2:i%2);
    for(int i=0;i<70;i++){
      var heart=hearts.get(s.random.nextInt(hearts.size()));var d=Direction.values()[s.random.nextInt(6)];int t=s.random.nextInt(TICKS);
      if(s.one(6))s.set(t,heart,state(Blocks.CREAKING_HEART).setValue(CreakingHeartBlock.AXIS,axes[s.random.nextInt(3)]));
      else s.set(t,heart.relative(d),s.one(3)?state(Blocks.AIR):s.any(logs).setValue(RotatedPillarBlock.AXIS,s.one(4)?axes[s.random.nextInt(3)]:d.getAxis()));
    }
    for(int i=0;i<110;i++){var heart=hearts.get(s.random.nextInt(hearts.size()));s.act(s.random.nextInt(TICKS),s.one(2)?"resin":"heart",heart.getX(),heart.getY(),heart.getZ(),s.random.nextInt(4)/3);}
  }

  /**
   * Icicles under packed ice, warm in places and with magma below some, that grow, melt and lose
   * their hold, and floors of brittle ice under many steps, some made by water beside blue ice.
   */
  static void glacier(Scene s){
    int top=FLOOR+4+s.random.nextInt(4);var roots=new ArrayList<BlockPos>();
    for(int x=MIN_X;x<MAX_X;x++)for(int z=MIN_Z;z<MAX_Z;z++){
      s.put(x,top,z,s.any(Blocks.PACKED_ICE,Blocks.PACKED_ICE,Blocks.PACKED_ICE,Blocks.PACKED_ICE,Blocks.BLUE_ICE,Blocks.STONE));
      if(s.one(24))s.put(x,FLOOR,z,state(Blocks.MAGMA_BLOCK));
    }
    for(int i=0;i<3;i++)s.put(s.x(),FLOOR+1+s.random.nextInt(3),s.z(),s.any(Blocks.GLOWSTONE,Blocks.TORCH,Blocks.SOUL_LANTERN));
    for(int i=0;i<110;i++){
      var root=new BlockPos(s.x(),top-1,s.z());spike(s,Blocks.ICICLE,root,Direction.DOWN,1+s.random.nextInt(Math.min(4,top-FLOOR-2)));roots.add(root);
      if(s.one(6)&&s.free(root.getX(),FLOOR+1,root.getZ()))s.put(root.getX(),FLOOR+1,root.getZ(),s.any(Blocks.MAGMA_BLOCK,Blocks.OAK_SLAB));
    }
    for(int i=0;i<24;i++)spike(s,Blocks.ICICLE,new BlockPos(s.x(),FLOOR+1,s.z()),Direction.UP,1+s.random.nextInt(3));
    for(int i=0;i<4;i++){
      int x=s.x(),z=s.z();
      for(int dx=0;dx<4;dx++)for(int dz=0;dz<4;dz++)if(!s.one(5))s.put(x+dx,FLOOR,z+dz,state(Blocks.BRITTLE_ICE).setValue(BrittleIceBlock.AGE,s.random.nextInt(4)));
      for(int k=0;k<60;k++)s.act(s.random.nextInt(TICKS),"step",x+s.random.nextInt(4),FLOOR,z+s.random.nextInt(4));
    }
    for(int i=0;i<3;i++){
      var pos=new BlockPos(s.x(),FLOOR+1,s.z());s.set(10+s.random.nextInt(60),pos.below(),state(Blocks.BLUE_ICE));
      s.set(80+s.random.nextInt(60),pos,state(Blocks.BLUE_ICE));s.set(150+s.random.nextInt(60),pos.relative(s.side()),state(Blocks.WATER));
    }
    for(int i=0;i<12;i++){var root=roots.get(s.random.nextInt(roots.size()));s.set(120+s.random.nextInt(TICKS-120),s.one(3)?root:root.above(),state(Blocks.STONE_BRICK_WALL));}
    for(int i=0;i<6;i++)s.set(s.random.nextInt(TICKS),new BlockPos(s.x(),FLOOR,s.z()),state(Blocks.GLASS_PANE));
  }

  /** The random ticks a scene of each kind takes a tick. */
  static final int[] DRAWS={10,10,36,40,0,2,0,40};

  static boolean draws(BlockState state){
    var block=state.getBlock();
    return state.isRandomlyTicking()&&(block instanceof LeavesBlock||block instanceof WeatheringCopper&&!(block instanceof ChestBlock)||block instanceof MushroomBlock||block instanceof VineBlock
      ||block instanceof ChorusFlowerBlock||block instanceof SpeleothemBlock||block instanceof EyeblossomBlock||block instanceof FlowerPotBlock);
  }

  public static void main(String[] args)throws Exception{
    int count=args.length>1?Integer.parseInt(args[1]):80;long seed=args.length>2?Long.parseLong(args[2]):31_004L;
    var probe=FluidOracle.probe(Probe.class,seed);var random=new Random(seed);
    probe.open=new int[StormOracle.WIDTH*StormOracle.DEPTH];probe.floor=FLOOR;probe.living=List.of();
    Method tickBlock=ServerLevel.class.getDeclaredMethod("tickBlock",BlockPos.class,Block.class);tickBlock.setAccessible(true);
    Method tickFluid=ServerLevel.class.getDeclaredMethod("tickFluid",BlockPos.class,Fluid.class);tickFluid.setAccessible(true);
    Method hit=BigDripleafBlock.class.getDeclaredMethod("onProjectileHit",Level.class,BlockState.class,BlockHitResult.class,net.minecraft.world.entity.projectile.Projectile.class);hit.setAccessible(true);
    Method inside=BigDripleafBlock.class.getDeclaredMethod("entityInside",BlockState.class,Level.class,BlockPos.class,Entity.class,InsideBlockEffectApplier.class,boolean.class);inside.setAccessible(true);
    Method resin=net.minecraft.world.level.block.entity.CreakingHeartBlockEntity.class.getDeclaredMethod("spreadResin",ServerLevel.class);resin.setAccessible(true);
    Method heartState=net.minecraft.world.level.block.entity.CreakingHeartBlockEntity.class.getDeclaredMethod("updateCreakingState",Level.class,BlockState.class,BlockPos.class,net.minecraft.world.level.block.entity.CreakingHeartBlockEntity.class);heartState.setAccessible(true);
    var levelRandom=Level.class.getDeclaredField("random");levelRandom.setAccessible(true);
    var hurts=FallingBlockEntity.class.getDeclaredField("fallDamagePerDistance");hurts.setAccessible(true);
    var cancel=FallingBlockEntity.class.getDeclaredField("cancelDrop");cancel.setAccessible(true);
    var stander=(StormOracle.Stub)StormOracle.unsafe().allocateInstance(StormOracle.Stub.class);StormOracle.set(Entity.class,"onGround",stander,true);StormOracle.set(Entity.class,"type",stander,net.minecraft.world.entity.EntityTypes.ARMOR_STAND);
    var lookup=FluidOracle.PROBE_LOOKUP.lookupOrThrow(Registries.BIOME);var types=FluidOracle.PROBE_LOOKUP.lookupOrThrow(Registries.DIMENSION_TYPE);
    var scenes=new JsonArray();var tally=new TreeMap<String,Integer>();int crossed=0;
    for(int n=0;n<count;n++){
      int kind=n%KINDS;long levelSeed=random.nextLong(),zoomSeed=random.nextLong();probe.random=RandomSource.create(levelSeed);levelRandom.set(probe,probe.random);
      // Mud gives no water in the Nether, where water evaporates and icicles melt.
      var world=(kind==3||kind==7)&&n/KINDS%4==1?"the_nether":"overworld";probe.dimension=world.equals("overworld")?Level.OVERWORLD:Level.NETHER;
      probe.type=types.getOrThrow(ResourceKey.create(Registries.DIMENSION_TYPE,Identifier.parse("minecraft:"+world))).value();
      Holder<Biome> plains=lookup.getOrThrow(ResourceKey.create(Registries.BIOME,Identifier.parse("minecraft:plains")));
      probe.biomes=new BiomeManager((qx,qy,qz)->plains,zoomSeed);probe.blossoms=TriState.DEFAULT;
      probe.attributes=EnvironmentAttributeSystem.builder().addConstantLayer(probe.type.attributes()).addPositionalLayer(EnvironmentAttributes.EYEBLOSSOM_OPEN,(base,pos,weights)->probe.blossoms)
        .addPositionalLayer(EnvironmentAttributes.CREAKING_ACTIVE,(base,pos,weights)->probe.blossoms==TriState.TRUE).build();
      probe.time=0;probe.subTick=0;probe.entityIds=0;probe.rules=new GameRules(FeatureFlags.DEFAULT_FLAGS);
      boolean vines=n%5!=0;probe.rules.set(GameRules.SPREAD_VINES,vines,null);
      probe.difficulty=Difficulty.NORMAL;probe.radius=-1;probe.player=new Vec3(MIN_X,FLOOR+1,MIN_Z);probe.raining=false;probe.thundering=false;
      probe.blockTicks=new LevelTicks<>(p->true);probe.fluidTicks=new LevelTicks<>(p->true);
      for(int cx=(MIN_X-EDGE)>>4;cx<=(MAX_X+EDGE)>>4;cx++)for(int cz=(MIN_Z-EDGE)>>4;cz<=(MAX_Z+EDGE)>>4;cz++){
        probe.blockTicks.addContainer(new ChunkPos(cx,cz),new LevelChunkTicks<>());probe.fluidTicks.addContainer(new ChunkPos(cx,cz),new LevelChunkTicks<>());
      }
      probe.cells=new HashMap<>();probe.fallen=new ArrayList<>();var s=new Scene(random,probe);
      for(int x=MIN_X-EDGE;x<MAX_X+EDGE;x++)for(int z=MIN_Z-EDGE;z<MAX_Z+EDGE;z++){s.put(x,FLOOR-1,z,state(Blocks.STONE));s.put(x,FLOOR,z,state(Blocks.STONE));}
      switch(kind){case 0->wood(s);case 1->copper(s);case 2->garden(s);case 3->cave(s);case 4->shore(s);case 5->meadow(s);case 6->hearts(s);default->glacier(s);}
      for(int t=0;t<TICKS;t++)for(int i=0;i<DRAWS[kind];i++)s.act(t,"random",0,0,0);
      var steps=new JsonArray();var last=new HashMap<>(probe.cells);probe.relight(last.keySet());
      for(int t=0;t<TICKS;t++){
        probe.time=t;probe.writes=new JsonArray();probe.events=new JsonArray();probe.fallen.clear();
        var now=new ArrayList<JsonArray>();List<BlockPos> drawn=null;
        for(var action:s.actions.getOrDefault(t,List.of())){
          var what=action.get(0).getAsString();
          var pos=action.size()>3?new BlockPos(action.get(1).getAsInt(),action.get(2).getAsInt(),action.get(3).getAsInt()):BlockPos.ZERO;var there=probe.cell(pos);
          switch(what){
            case "set"->probe.setBlock(pos,Block.stateById(action.get(4).getAsInt()),Block.UPDATE_ALL);
            case "blossoms"->probe.blossoms=new TriState[]{TriState.FALSE,TriState.TRUE,TriState.DEFAULT}[action.get(1).getAsInt()];
            case "heart","resin"->{
              if(!there.is(Blocks.CREAKING_HEART))continue;
              var heart=new net.minecraft.world.level.block.entity.CreakingHeartBlockEntity(pos,there);
              if(what.equals("resin")){
                var clump=(Optional<?>)resin.invoke(heart,probe);
                clump.ifPresent(at->probe.playSound(null,(BlockPos)at,RedstoneOracle.event("block.resin.place"),SoundSource.BLOCKS,1.0F,1.0F));
                tally.merge("resin",clump.isPresent()?1:0,Integer::sum);
              }else{
                if(action.get(4).getAsInt()==1)heart.setCreakingInfo(new UUID(1,2));
                var next=(BlockState)heartState.invoke(null,probe,there,pos,heart);if(next!=there)probe.setBlockAndUpdate(pos,next);
              }
            }
            case "step"->{
              if(!there.is(Blocks.BRITTLE_ICE))continue;
              there.getBlock().stepOn(probe,pos,there,stander);
            }
            case "hit","stand"->{
              if(!there.is(Blocks.BIG_DRIPLEAF))continue;
              if(what.equals("hit"))hit.invoke(there.getBlock(),probe,there,new BlockHitResult(Vec3.atCenterOf(pos),Direction.UP,pos,false),null);
              else{StormOracle.set(Entity.class,"position",stander,new Vec3(pos.getX()+0.5,pos.getY()+0.9375,pos.getZ()+0.5));inside.invoke(there.getBlock(),there,probe,pos,stander,null,true);}
            }
            default->{
              // The cells that tick randomly as the tick's draws begin.
              if(drawn==null){drawn=new ArrayList<>();for(var e:probe.cells.entrySet())if(draws(e.getValue()))drawn.add(e.getKey());drawn.sort(Comparator.naturalOrder());}
              if(drawn.isEmpty())continue;
              pos=drawn.get(random.nextInt(drawn.size()));there=probe.cell(pos);if(!draws(there))continue;
              action=FluidOracle.row(pos);var row=new JsonArray();row.add("random");action.forEach(row::add);action=row;
              there.randomTick(probe,pos,probe.random);
            }
          }
          now.add(action);
        }
        probe.blockTicks.tick(t,65536,(pos,block)->FluidOracle.invoke(tickBlock,probe,pos,block));
        probe.fluidTicks.tick(t,65536,(pos,fluid)->FluidOracle.invoke(tickFluid,probe,pos,fluid));
        for(var entity:probe.fallen){
          var state=entity.getBlockState();int damage=cancel.getBoolean(entity)?255:(int)hurts.getFloat(entity);
          probe.events.add(FluidOracle.row(BlockPos.containing(entity.getX(),entity.getY(),entity.getZ()),-5,Block.getId(state)|damage<<16));
          tally.merge("fell "+BuiltInRegistries.BLOCK.getKey(state.getBlock()).getPath(),1,Integer::sum);
        }
        var changed=new HashSet<BlockPos>();boolean west=false,east=false;
        for(var w:probe.writes){
          var row=w.getAsJsonArray();var pos=new BlockPos(row.get(0).getAsInt(),row.get(1).getAsInt(),row.get(2).getAsInt());changed.add(pos);if(pos.getX()<128)west=true;else east=true;
        }
        if(west&&east)crossed++;
        for(var pos:changed){
          var old=last.getOrDefault(pos,state(Blocks.AIR));var written=probe.cell(pos);last.put(pos,written);if(old==written)continue;
          var a=old.getBlock();var b=written.getBlock();String what=null;
          if(a instanceof LeavesBlock)what=written.isAir()?"leaves gone":"leaves farther";
          else if(b instanceof MushroomBlock)what="mushrooms";
          else if(b instanceof VineBlock)what="vines";
          else if(b instanceof ChorusFlowerBlock||b instanceof ChorusPlantBlock)what="chorus grew";
          else if(a instanceof ChorusPlantBlock)what="chorus broke";
          else if(b instanceof SpeleothemBlock&&(old.isAir()||a==Blocks.WATER))what="speleothems grew "+(b==Blocks.SULFUR_SPIKE?"sulfur":b==Blocks.ICICLE?"ice":"dripstone");
          else if(a==Blocks.ICICLE&&b!=Blocks.ICICLE)what="icicles went";
          else if(a==Blocks.BRITTLE_ICE)what=a==b?"brittle ice cracked":"brittle ice broke";
          else if(b==Blocks.BRITTLE_ICE)what="brittle ice froze";
          else if(b==Blocks.CLAY)what="mud dried";
          else if(b instanceof LayeredCauldronBlock||b==Blocks.LAVA_CAULDRON)what="cauldrons filled "+(b==Blocks.LAVA_CAULDRON?"lava":"water");
          else if(b==Blocks.SPONGE&&world.equals("the_nether"))what="sponges dried";
          else if(b==Blocks.WET_SPONGE)what="sponges soaked";
          else if(b instanceof EyeblossomBlock)what="eyeblossoms";
          else if(b instanceof FlowerPotBlock)what="potted eyeblossoms";
          else if(b instanceof BigDripleafBlock)what="dripleaves tilted";
          else if(b instanceof CopperBulbBlock&&a==b)what="bulbs flipped";
          else if(b instanceof AbstractSkullBlock)what="heads powered";
          else if(b instanceof ScaffoldingBlock&&a==b)what="scaffolding moved";
          else if(b==Blocks.CREAKING_HEART&&a==b)what="hearts "+written.getValue(CreakingHeartBlock.STATE).getSerializedName();
          else if(b instanceof WeatheringCopper||a instanceof WeatheringCopper&&!written.isAir())what="copper aged";
          if(what!=null)tally.merge(what,1,Integer::sum);
        }
        probe.relight(changed);
        if(!now.isEmpty()||!probe.writes.isEmpty()||!probe.events.isEmpty()){
          var step=new JsonObject();step.addProperty("t",t);var acts=new JsonArray();now.forEach(acts::add);step.add("actions",acts);
          step.add("items",new JsonArray());step.add("writes",probe.writes);step.add("events",probe.events);steps.add(step);
        }
      }
      var row=new JsonObject();row.addProperty("seed",levelSeed);row.addProperty("zoom_seed",zoomSeed);row.addProperty("dimension","minecraft:"+world);
      row.addProperty("difficulty",2);row.addProperty("raining",false);row.addProperty("tnt_explodes",true);row.addProperty("spread_vines",vines);row.addProperty("radius",-1);
      var player=new JsonArray();player.add(probe.player.x);player.add(probe.player.y);player.add(probe.player.z);row.add("player",player);
      var biomeRow=new JsonArray();biomeRow.add("minecraft:plains");biomeRow.add("minecraft:plains");row.add("biomes",biomeRow);
      row.addProperty("water_conversion",true);row.addProperty("lava_conversion",false);row.addProperty("fire_spread",true);
      var cells=new JsonArray();s.cells.forEach((pos,state)->cells.add(FluidOracle.row(pos,Block.getId(state))));row.add("cells",cells);row.add("steps",steps);scenes.add(row);
    }
    var result=new JsonObject();result.addProperty("ticks",TICKS);result.add("scenes",scenes);
    Files.writeString(Path.of(args[0]),new Gson().toJson(result)+"\n");
    var least=Map.ofEntries(Map.entry("leaves gone",300),Map.entry("leaves farther",300),Map.entry("copper aged",300),Map.entry("bulbs flipped",50),Map.entry("mushrooms",30),Map.entry("vines",25),
      Map.entry("chorus grew",60),Map.entry("chorus broke",10),Map.entry("speleothems grew dripstone",40),Map.entry("speleothems grew sulfur",5),Map.entry("mud dried",20),Map.entry("cauldrons filled water",30),
      Map.entry("cauldrons filled lava",1),Map.entry("sponges soaked",10),Map.entry("sponges dried",4),Map.entry("eyeblossoms",300),Map.entry("potted eyeblossoms",20),Map.entry("dripleaves tilted",60),Map.entry("heads powered",10),
      Map.entry("scaffolding moved",10),Map.entry("fell scaffolding",5),Map.entry("fell pointed_dripstone",30),Map.entry("fell suspicious_sand",10),
      Map.entry("hearts awake",40),Map.entry("hearts dormant",40),Map.entry("hearts uprooted",40),Map.entry("resin",200),
      Map.entry("speleothems grew ice",20),Map.entry("icicles went",60),Map.entry("fell icicle",60),Map.entry("brittle ice cracked",60),Map.entry("brittle ice broke",20),Map.entry("brittle ice froze",3));
    for(var entry:least.entrySet())if(count>=60&&tally.getOrDefault(entry.getKey(),0)<entry.getValue())throw new AssertionError("thin scenes: "+entry.getKey()+" in "+tally);
    System.out.println("PASS: "+count+" scenes of "+TICKS+" ticks, "+crossed+" of them on both sides of a section line: "+tally);
  }
}
