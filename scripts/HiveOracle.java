import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.SharedConstants;
import net.minecraft.core.*;
import net.minecraft.core.registries.*;
import net.minecraft.server.Bootstrap;
import net.minecraft.server.level.*;
import net.minecraft.server.packs.*;
import net.minecraft.server.packs.repository.ServerPacksSource;
import net.minecraft.server.packs.resources.MultiPackResourceManager;
import net.minecraft.tags.*;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.entity.BlockEntity;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.material.FluidState;

/**
 * Hives (VMC-043j2): for every block state, whether the smoke of a campfire
 * passes it (`CampfireBlock.isSmokeyPos`), whether bees come out into it, and
 * whether it is a fire that drives them out; smoke through random columns.
 */
public class HiveOracle {
  static final BlockPos HIVE = new BlockPos(8, 70, 8);

  static class Level extends ServerLevel {
    Map<BlockPos,BlockState> blocks;
    private Level() { super(null,null,null,null,null,null,false,0L,List.of(),false); }
    public BlockState getBlockState(BlockPos p) { return blocks.getOrDefault(p, Blocks.AIR.defaultBlockState()); }
    public FluidState getFluidState(BlockPos p) { return getBlockState(p).getFluidState(); }
    public BlockEntity getBlockEntity(BlockPos p) { return null; }
    public int getHeight() { return 384; }
    public int getMinY() { return -64; }
  }

  // The smoke at the hive over `column`, the cell below it first.
  static boolean smoke(Level level, BlockState... column) {
    level.blocks.clear();
    for (int i = 0; i < column.length; i++) level.blocks.put(HIVE.below(i + 1), column[i]);
    return CampfireBlock.isSmokeyPos(level, HIVE);
  }

  // `is(BlockTags.CAMPFIRES)` needs the data packs' tags.
  static void tags() throws Exception {
    try (var resources = new MultiPackResourceManager(PackType.SERVER_DATA, List.of(ServerPacksSource.createVanillaPackSource().fullResources()))) {
      var tags = TagLoader.loadTagsForRegistry(resources, Registries.BLOCK, (id, required) -> BuiltInRegistries.BLOCK.get(id));
      var bind = Holder.Reference.class.getDeclaredMethod("bindTags", Collection.class); bind.setAccessible(true);
      var by = new HashMap<Holder<?>,Set<TagKey<Block>>>();
      tags.forEach((tag, holders) -> holders.forEach(h -> by.computeIfAbsent(h, x -> new HashSet<>()).add(tag)));
      for (var h : BuiltInRegistries.BLOCK.listElements().toList()) bind.invoke(h, by.getOrDefault(h, Set.of()));
    }
  }

  static char digit(boolean b) { return b ? '1' : '0'; }

  public static void main(String[] args) throws Exception {
    SharedConstants.tryDetectVersion(); Bootstrap.bootStrap(); tags();
    var uf = sun.misc.Unsafe.class.getDeclaredField("theUnsafe"); uf.setAccessible(true);
    var level = (Level)((sun.misc.Unsafe)uf.get(null)).allocateInstance(Level.class);
    level.blocks = new HashMap<>();
    var air = Blocks.AIR.defaultBlockState();
    var lit = Blocks.CAMPFIRE.defaultBlockState().setValue(CampfireBlock.LIT, true);
    var soul = Blocks.SOUL_CAMPFIRE.defaultBlockState().setValue(CampfireBlock.LIT, true);
    var out = new JsonObject();
    StringBuilder high = new StringBuilder(), low = new StringBuilder(), front = new StringBuilder(), fire = new StringBuilder();
    int states = Block.BLOCK_STATE_REGISTRY.size();
    for (int id = 0; id < states; id++) {
      var state = Block.stateById(id);
      high.append(digit(smoke(level, state, air, lit)));
      low.append(digit(smoke(level, air, state, soul)));
      level.blocks.clear(); level.blocks.put(HIVE.north(), state);
      front.append(digit(state.getCollisionShape(level, HIVE.north()).isEmpty()));
      fire.append(digit(state.getBlock() instanceof FireBlock));
    }
    out.addProperty("high", high.toString()); out.addProperty("low", low.toString());
    out.addProperty("front", front.toString()); out.addProperty("fire", fire.toString());

    var random = new Random(43_102);
    var some = new BlockState[]{air, air, air, lit, soul, Blocks.CAMPFIRE.defaultBlockState().setValue(CampfireBlock.LIT, false),
      Blocks.STONE.defaultBlockState(), Blocks.OAK_FENCE.defaultBlockState(), Blocks.MOSS_CARPET.defaultBlockState(), Blocks.HOPPER.defaultBlockState()};
    var columns = new JsonArray();
    for (int n = 0; n < 2000; n++) {
      var column = new BlockState[7];
      var row = new JsonArray();
      for (int i = 0; i < 7; i++) { column[i] = some[random.nextInt(some.length)]; row.add(Block.getId(column[i])); }
      row.add(smoke(level, column) ? 1 : 0);
      columns.add(row);
    }
    out.add("columns", columns);
    Files.writeString(Path.of(args[0]), out.toString());
  }
}
