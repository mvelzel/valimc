import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.*;
import net.minecraft.core.component.BlockTransformer;
import net.minecraft.core.registries.*;
import net.minecraft.util.RandomSource;
import net.minecraft.world.*;
import net.minecraft.world.item.*;
import net.minecraft.world.item.context.UseOnContext;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.phys.*;

/**
 * Block transformers of a data pack at work (VMC-008c6): `TransformOracle PACK OUT [SCENES [SEED]]`
 * uses each transformer of the registry that PACK makes on cells among random neighbours
 * (`BlockTransformer.transformBlock`), about half of them ones it changes. A scene: the transformer,
 * the cells, the clicked face, the seed of the level's random, what vanilla wrote, whether the use
 * did anything and the particles it sent (a level event, 0 none).
 */
public class TransformOracle {
  static { net.minecraft.SharedConstants.tryDetectVersion(); net.minecraft.server.Bootstrap.bootStrap(); }
  static final BlockPos AT = new BlockPos(131, 70, 3);
  static final Block[] AROUND = {Blocks.AIR, Blocks.AIR, Blocks.CAVE_AIR, Blocks.STONE, Blocks.DIRT, Blocks.WATER, Blocks.OAK_LEAVES,
      Blocks.OAK_FENCE, Blocks.OAK_STAIRS, Blocks.GRASS_BLOCK, Blocks.COPPER_CHEST.weathering().unaffected(), Blocks.POPPY};

  static BlockState any(Random random, List<BlockState> states) { return states.get(random.nextInt(states.size())); }

  public static void main(String[] a) throws Exception {
    var probe = GrowthOracle.probe(0); probe.access = WorldgenFactsOracle.loadRegistries(List.of(Path.of(a[0])));
    int count = a.length > 2 ? Integer.parseInt(a[2]) : 4000; long seed = a.length > 3 ? Long.parseLong(a[3]) : 8_006L;
    var random = new Random(seed); var states = new ArrayList<BlockState>(); Block.BLOCK_STATE_REGISTRY.forEach(states::add);
    // The biome of a cell the engine's stores tell none of.
    probe.biome = probe.access.lookupOrThrow(Registries.BIOME).asHolderIdMap().byId(0);
    var transformers = probe.access.lookupOrThrow(Registries.BLOCK_TRANSFORMER).listElements().toList();
    var scenes = new JsonArray(); int used = 0; var changed = new HashMap<Object, List<BlockState>>();
    for (int n = 0; n < count; n++) {
      var transformer = transformers.get(n % transformers.size());
      // The cells that some entry of it changes, looked for once.
      var likely = changed.computeIfAbsent(transformer, t -> {
        var out = new ArrayList<BlockState>();
        for (var state : states) {
          probe.cells = new HashMap<>(Map.of(AT, state)); probe.random = RandomSource.create(1);
          for (var entry : transformer.value().transforms()) {
            var next = entry.blockStateProvider().value().getOptionalState(probe, probe.random, AT);
            if (next != null && next != state) { out.add(state); break; }
          }
        }
        return out;
      });
      probe.cells = new HashMap<>();
      for (var pos : BlockPos.betweenClosed(AT.offset(-1, -1, -1), AT.offset(1, 1, 1)))
        probe.cells.put(pos.immutable(), AROUND[random.nextInt(AROUND.length)].defaultBlockState());
      probe.cells.put(AT, likely.isEmpty() || random.nextInt(8) == 0 ? any(random, states) : any(random, likely));
      var face = Direction.values()[random.nextInt(6)]; long level = random.nextLong();
      var scene = new JsonObject(); var cells = new JsonArray();
      probe.cells.forEach((pos, state) -> cells.add(GrowthOracle.row(pos, Block.getId(state))));
      scene.addProperty("transformer", transformer.key().identifier().toString()); scene.add("cells", cells);
      scene.addProperty("face", face.get3DDataValue()); scene.addProperty("seed", level);
      probe.random = RandomSource.create(level); probe.writes = new JsonArray(); probe.events = new JsonArray();
      probe.time = 0; probe.subTick = 0; GrowthOracle.ticks(probe);
      var hit = new BlockHitResult(Vec3.atCenterOf(AT), face, AT, false);
      // From the off hand, which a shield there does not keep from use.
      var result = transformer.value().transformBlock(new UseOnContext(probe, null, InteractionHand.OFF_HAND, new ItemStack(Items.IRON_AXE), hit) {});
      int particle = 0; for (var event : probe.events) { int type = event.getAsJsonArray().get(3).getAsInt(); if (type >= 3003 && type <= 3005) particle = type; }
      scene.add("writes", probe.writes); scene.addProperty("used", result.consumesAction()); scene.addProperty("particle", particle);
      if (result.consumesAction()) used++;
      scenes.add(scene);
    }
    if (used < count / 4 || used == count) throw new AssertionError("scenes miss a case: " + used + " used");
    var out = new JsonObject(); out.add("scenes", scenes); Files.writeString(Path.of(a[1]), new Gson().toJson(out));
    System.out.println("PASS: " + count + " uses of " + transformers.size() + " block transformers, " + used + " change a block");
    System.exit(0);
  }
}
