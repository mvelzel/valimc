import com.google.common.collect.Iterables;
import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import java.util.function.Predicate;
import net.minecraft.core.BlockPos;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.server.level.ServerLevel;
import net.minecraft.util.Continuation;
import net.minecraft.world.entity.ContainerUser;
import net.minecraft.world.item.HoneycombItem;
import net.minecraft.world.level.LevelReader;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.entity.BlockEntity;
import net.minecraft.world.level.block.entity.ChestBlockEntity;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.blockscan.BlockStateConsumer;
import net.minecraft.world.level.blockscan.OrderedBlockMatcher;
import net.minecraft.world.level.levelgen.LegacyRandomSource;

/**
 * Copper weathering and waxing (VMC-032c4), from pinned 26.3. Two modes:
 *
 * - `facts OUT`: every block whose age is a `WeatheringCopper.WeatherState`
 *   (`ChangeOverTimeBlock`) with that age, `WeatheringCopper.NEXT_BY_BLOCK`
 *   and `HoneycombItem.WAXABLES`, by block name.
 * - `cases OUT`: a weathering copper chest's real `randomTick` among random
 *   copper neighbours within Manhattan distance 4, open or not, with scripted
 *   `nextFloat` draws: the draws it took and the state it set, if any.
 */
public class CopperOracle {
  /** A level holding a few blocks; the Manhattan scan reads them directly. */
  static class World extends ServerLevel {
    Map<BlockPos, BlockState> blocks; Map<BlockPos, BlockEntity> entities; List<Object[]> sets;
    private World(){super(null,null,null,null,null,null,false,0L,List.of(),false);}
    public BlockState getBlockState(BlockPos pos){return blocks.getOrDefault(pos,Blocks.AIR.defaultBlockState());}
    public BlockEntity getBlockEntity(BlockPos pos){return entities.get(pos);}
    public boolean setBlock(BlockPos pos,BlockState state,int flags,int limit){sets.add(new Object[]{pos.immutable(),state});return true;}
    public OrderedBlockMatcher findBlocksInManhattan(BlockPos origin,int range){return new Matcher(this,BlockPos.withinManhattan(origin,range));}
  }

  /** `OrderedBlockMatcher` over block states read one by one, without chunk sections. */
  static class Matcher extends OrderedBlockMatcher {
    final LevelReader level; Iterable<BlockPos> positions; Predicate<BlockState> states=s->true;
    Matcher(LevelReader level,Iterable<BlockPos> positions){super(level,positions);this.level=level;this.positions=positions;}
    public OrderedBlockMatcher filterPos(Predicate<? super BlockPos> p){positions=Iterables.filter(positions,p::test);return this;}
    public OrderedBlockMatcher filterState(Predicate<BlockState> p){var old=states;states=s->old.test(s)&&p.test(s);return this;}
    public boolean forEachUntil(BlockStateConsumer consumer){
      for(var pos:positions){var s=level.getBlockState(pos);if(states.test(s)&&consumer.apply(pos,s)==Continuation.ABORT)return true;}
      return false;
    }
  }

  /** `nextFloat` from a script, counting the draws. */
  static class Draws extends LegacyRandomSource {
    final Deque<Float> floats; int used;
    Draws(List<Float> floats){super(0L);this.floats=new ArrayDeque<>(floats);}
    public float nextFloat(){used++;return floats.removeFirst();}
  }

  static String name(Block block){return BuiltInRegistries.BLOCK.getKey(block).getPath();}

  public static void main(String[] args)throws Exception {
    MiningToolOracle.initialize();
    var out=new JsonObject();out.addProperty("version","26.3");out.addProperty("data_version",5023);
    out.addProperty("server_sha1","33680f5f2ac32864d6d7cf5e56a705fdb3e05f4c");
    if(args[0].equals("facts"))facts(out);else cases(out);
    Files.writeString(Path.of(args[1]),new GsonBuilder().setPrettyPrinting().create().toJson(out)+"\n");
  }

  static void facts(JsonObject out){
    var ages=new JsonArray();
    for(var block:BuiltInRegistries.BLOCK)
      if(block instanceof ChangeOverTimeBlock<?> c&&c.getAge() instanceof WeatheringCopper.WeatherState age){
        var row=new JsonArray();row.add(name(block));row.add(age.ordinal());ages.add(row);
      }
    out.add("ages",ages);
    out.add("next",pairs(WeatheringCopper.NEXT_BY_BLOCK.get()));
    out.add("waxed",pairs(HoneycombItem.WAXABLES.get()));
    System.out.println("PASS: "+ages.size()+" weathering copper blocks and their waxed forms");
  }

  static JsonArray pairs(Map<Block,Block> map){
    var rows=new ArrayList<Block[]>();
    for(var e:map.entrySet())rows.add(new Block[]{e.getKey(),e.getValue()});
    rows.sort(Comparator.comparingInt(r->BuiltInRegistries.BLOCK.getId(r[0])));
    var array=new JsonArray();
    for(var r:rows){var row=new JsonArray();row.add(name(r[0]));row.add(name(r[1]));array.add(row);}
    return array;
  }

  static void cases(JsonObject out)throws Exception {
    var f=sun.misc.Unsafe.class.getDeclaredField("theUnsafe");f.setAccessible(true);var u=(sun.misc.Unsafe)f.get(null);
    var neighbours=new ArrayList<BlockState>();
    for(var block:BuiltInRegistries.BLOCK){
      var key=name(block);
      if(key.contains("copper")&&!key.contains("golem")&&!key.contains("ore"))neighbours.add(block.defaultBlockState());
    }
    neighbours.add(Blocks.STONE.defaultBlockState());
    var chests=new ArrayList<BlockState>();
    for(var block:BuiltInRegistries.BLOCK)if(block instanceof WeatheringCopperChestBlock)chests.addAll(block.getStateDefinition().getPossibleStates());
    var random=new Random(32_4L);var cases=new JsonArray();
    var center=new BlockPos(0,64,0);var cells=new ArrayList<BlockPos>();
    BlockPos.withinManhattan(center,4).forEach(p->{if(!p.equals(center))cells.add(p.immutable());});
    for(int i=0;i<4000;i++){
      var chest=chests.get(random.nextInt(chests.size()));
      var world=(World)u.allocateInstance(World.class);
      world.blocks=new HashMap<>();world.entities=new HashMap<>();world.sets=new ArrayList<>();
      world.blocks.put(center,chest);
      boolean open=random.nextInt(8)==0;
      world.entities.put(center,new ChestBlockEntity(center,chest){
        public List<ContainerUser> getEntitiesWithContainerOpen(){return open?Collections.singletonList(null):List.of();}
      });
      int count=random.nextInt(4)==0?0:1+random.nextInt(random.nextBoolean()?3:12);
      var placed=new JsonArray();
      for(int n=0;n<count;n++){
        var at=cells.get(random.nextInt(cells.size()));var state=neighbours.get(random.nextInt(neighbours.size()));
        world.blocks.put(at,state);
      }
      for(var e:world.blocks.entrySet())if(!e.getKey().equals(center)){
        var row=new JsonArray();row.add(e.getKey().getX()-center.getX());row.add(e.getKey().getY()-center.getY());
        row.add(e.getKey().getZ()-center.getZ());row.add(Block.getId(e.getValue()));placed.add(row);
      }
      // A gate draw below 0.05688889 most of the time, then the chance draw: both whole multiples of 2^-24.
      var draws=new ArrayList<Float>();
      draws.add((random.nextInt(4)==0?random.nextInt(1<<24):random.nextInt(954_437))/(float)(1<<24));
      draws.add(random.nextInt(1<<24)/(float)(1<<24));
      var rs=new Draws(draws);
      chest.randomTick(world,center,rs);
      var row=new JsonObject();row.addProperty("state",Block.getId(chest));row.addProperty("open",open);
      row.add("neighbours",placed);
      var used=new JsonArray();for(int d=0;d<rs.used;d++)used.add((int)(draws.get(d)*(1<<24)));row.add("draws",used);
      if(world.sets.size()>1)throw new AssertionError("More than one write");
      if(world.sets.isEmpty())row.add("set",JsonNull.INSTANCE);
      else{
        if(!world.sets.get(0)[0].equals(center))throw new AssertionError("Wrote elsewhere");
        row.addProperty("set",Block.getId((BlockState)world.sets.get(0)[1]));
      }
      cases.add(row);
    }
    out.add("cases",cases);
    long changed=0;for(var c:cases)if(!c.getAsJsonObject().get("set").isJsonNull())changed++;
    System.out.println("PASS: "+cases.size()+" copper chest random ticks, "+changed+" weathered");
  }
}
