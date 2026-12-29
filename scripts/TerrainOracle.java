import com.google.gson.*;
import java.lang.reflect.Method;
import java.nio.file.*;
import java.util.*;
import java.util.function.Function;
import net.minecraft.core.BlockPos;
import net.minecraft.core.Holder;
import net.minecraft.core.HolderGetter;
import net.minecraft.resources.ResourceKey;
import net.minecraft.world.level.biome.Biome;
import net.minecraft.world.level.biome.BiomeManager;
import net.minecraft.world.level.biome.NoiseBiomeResolver;
import net.minecraft.util.context.ContextMap;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.chunk.status.ChunkStatus;
import net.minecraft.world.level.levelgen.Beardifier;
import net.minecraft.world.level.chunk.CarvingMask;
import net.minecraft.world.level.levelgen.ChunkTerrainBuilder;
import net.minecraft.world.level.levelgen.NoiseColumn;
import net.minecraft.world.level.levelgen.VerticalAnchor;
import net.minecraft.world.level.biome.Climate;
import net.minecraft.world.level.biome.MultiNoiseBiomeSourceParameterList;
import net.minecraft.world.level.biome.TheEndBiomeSource;
import net.minecraft.world.level.levelgen.densityfunction.DensityBuffer;
import net.minecraft.world.level.levelgen.densityfunction.SamplerContext;
import net.minecraft.core.registries.Registries;
import net.minecraft.data.registries.VanillaRegistries;
import net.minecraft.world.level.ChunkPos;
import net.minecraft.world.level.LevelHeightAccessor;
import net.minecraft.world.level.biome.Biomes;
import net.minecraft.server.level.WorldGenRegion;
import net.minecraft.world.level.biome.BiomeSource;
import net.minecraft.world.level.biome.MultiNoiseBiomeSource;
import net.minecraft.world.level.block.Block;
import net.minecraft.world.level.chunk.ChunkAccess;
import net.minecraft.world.level.chunk.ProtoChunk;
import net.minecraft.world.level.chunk.UpgradeData;
import net.minecraft.world.level.levelgen.Heightmap;
import net.minecraft.world.level.levelgen.NoiseBasedChunkGenerator;
import net.minecraft.world.level.levelgen.NoiseChunk;
import net.minecraft.world.level.levelgen.NoiseGeneratorSettings;
import net.minecraft.world.level.levelgen.RandomState;
import net.minecraft.world.level.levelgen.blending.Blender;
import net.minecraft.world.level.levelgen.densityfunction.DensityVolume;

/**
 * Vanilla terrain (VMC-024). `fill OUT`: for three seeds and every noise
 * settings entry, eight chunks (two next to the origin, five within 32,000
 * blocks, one up to 30,000,000 blocks away) get the noise columns vanilla's `buildTerrain` works on, solid
 * terrain as stone, with a noise chunk built as chunk generation builds it but
 * without structures (no beardifier) or blending. `surface OUT` runs vanilla's
 * `ChunkTerrainBuilder` over them without a carving mask, `carve OUT` with the
 * generator's own mask; the chunk's biomes are filled per block first, as
 * status `biomes` does (multi-noise presets: overworld, or nether for the
 * nether settings; the End's biome source for the end settings), each chunk
 * from a fresh lookup history. Per chunk: the state ids run-length encoded in
 * volume order (Y fastest from the bottom, then X, then Z) as [id, count]
 * pairs, and the positions marked for fluid post-processing. `all FILL SURFACE
 * CARVE` writes the three at once (VMC-076d).
 *
 * `bench OUT [overworld|nether|end X0 Z0]` times vanilla's noise fill
 * (a fresh noise chunk's columns) on one thread for the 64 chunks of one
 * 8 × 8 area at seed 20261020 (the overworld's from (0, 0) unless named;
 * eight warm-up and ten timed passes), and the same chunks through
 * `buildTerrain`'s steps (without a world region,
 * so carver biomes are looked up per chunk), for `bench/worldgen_terrain.exs`.
 */
public class TerrainOracle {
  public static void main(String[] args) throws Exception {
    if (args[0].equals("bench")) {
      String dimension = args.length > 2 ? args[2] : "overworld";
      int x0 = args.length > 4 ? Integer.parseInt(args[3]) : 0;
      int z0 = args.length > 4 ? Integer.parseInt(args[4]) : 0;
      bench(Path.of(args[1]), dimension, x0, z0);
      return;
    }
    var factory = ChunkOracle.factory();
    var lookup = VanillaRegistries.createWorldLookup();
    var noises = lookup.lookupOrThrow(Registries.NOISE);
    var plains = lookup.lookupOrThrow(Registries.BIOME).getOrThrow(Biomes.PLAINS);
    var settingsList = lookup.lookupOrThrow(Registries.NOISE_SETTINGS).listElements()
        .sorted(Comparator.comparing(h -> h.key().identifier().toString())).toList();
    boolean all = args[0].equals("all");
    boolean carve = all || args[0].equals("carve");
    boolean surface = carve || args[0].equals("surface");
    var biomeLookup = lookup.lookupOrThrow(Registries.BIOME);
    var gen = new Random(20261020L);
    long[] seeds = {20261020L, -8172645723L, gen.nextLong()};
    var cases = new JsonArray();
    var surfaced = new JsonArray();
    var carvedOut = new JsonArray();
    long[] blocks = {0};

    for (long seed : seeds) {
      for (var holder : settingsList) {
        var settings = holder.value();
        var state = RandomState.createForTesting(noises, seed, settings);
        var settingsId = holder.key().identifier().toString();
        BiomeSource biomeSource = settingsId.equals("minecraft:end")
            ? TheEndBiomeSource.create(biomeLookup)
            : MultiNoiseBiomeSource.createFromList(freshList(settingsId.equals("minecraft:nether")
                ? MultiNoiseBiomeSourceParameterList.Preset.NETHER : MultiNoiseBiomeSourceParameterList.Preset.OVERWORLD, biomeLookup));
        var generator = new NoiseBasedChunkGenerator(biomeSource, holder);
        int minY = settings.noiseSettings().minY(), height = settings.noiseSettings().height();
        var heights = LevelHeightAccessor.create(minY, height);
        var positions = new ArrayList<>(List.of(new ChunkPos(0, 0), new ChunkPos(-1, 2)));
        for (int i = 0; i < 5; i++) positions.add(new ChunkPos(gen.nextInt(4001) - 2000, gen.nextInt(4001) - 2000));
        positions.add(new ChunkPos(gen.nextInt(3_750_001) - 1_875_000, gen.nextInt(3_750_001) - 1_875_000));
        var steps = new Steps(generator, state, heights);
        var source = settingsId.equals("minecraft:end") ? "end" : settingsId.equals("minecraft:nether") ? "nether" : "overworld";
        for (var pos : positions) {
          try (var noiseChunk = steps.noiseChunk(pos, null)) {
            if (all || !surface) {
              var chunk = new ProtoChunk(pos, UpgradeData.EMPTY, heights, factory, null);
              steps.noise(chunk, noiseChunk);
              cases.add(row(chunk, seed, settingsId, pos, minY, height, blocks));
            }
            if (!surface) continue;
            var columns = new HashMap<ChunkPos, Holder<Biome>[]>();
            var resolver = resolver(p -> columns.computeIfAbsent(p, q -> chunkBiomes(state, source, biomeLookup, q, minY, height)), minY, height);
            for (boolean carved : carve && !all ? new boolean[] {true} : carve ? new boolean[] {false, true} : new boolean[] {false}) {
              var chunk = new ProtoChunk(pos, UpgradeData.EMPTY, heights, factory, null);
              steps.biomes(chunk, resolver);
              steps.fill(chunk, noiseChunk, carved);
              var row = row(chunk, seed, settingsId, pos, minY, height, blocks);
              row.add("biomes", biomeRuns(chunk));
              (all ? carved ? carvedOut : surfaced : cases).add(row);
            }
          }
        }
      }
    }
    var outputs = all ? List.of(cases, surfaced, carvedOut) : List.of(cases);
    for (int i = 0; i < outputs.size(); i++) {
      var out = new JsonObject();
      out.add("cases", outputs.get(i));
      Files.writeString(Path.of(args[i + 1]), new Gson().toJson(out));
    }
    System.out.println("PASS: " + cases.size() + " vanilla " + (all ? "filled, surfaced and carved" : carve ? "carved" : surface ? "surfaced" : "noise-filled")
        + " chunks over " + seeds.length + " seeds and " + settingsList.size() + " noise settings (" + blocks[0] + " blocks)");
  }

  /** A chunk's quart biomes ({@link #chunkBiomes}) as chunk generation reads them: clamped to the chunk's height. */
  static NoiseBiomeResolver resolver(Function<ChunkPos, Holder<Biome>[]> biomesOf, int minY, int height) {
    int minQuart = minY >> 2;
    return (qx, qy, qz) -> {
      int clamped = Math.clamp(qy, minQuart, minQuart + (height >> 2) - 1) - minQuart;
      return biomesOf.apply(new ChunkPos(qx >> 2, qz >> 2))[(clamped >> 2) * 64 + ((clamped & 3) * 4 + (qz & 3)) * 4 + (qx & 3)];
    };
  }

  /** The steps of vanilla's `buildTerrain` for one generator, without a world region or blending. */
  static final class Steps {
    final NoiseBasedChunkGenerator generator;
    final RandomState state;
    final LevelHeightAccessor heights;
    final NoiseGeneratorSettings settings;
    private final Method createNoiseChunk;
    private final Method carvingMask;

    Steps(NoiseBasedChunkGenerator generator, RandomState state, LevelHeightAccessor heights) throws ReflectiveOperationException {
      this.generator = generator;
      this.state = state;
      this.heights = heights;
      this.settings = generator.generatorSettings().value();
      createNoiseChunk = NoiseBasedChunkGenerator.class.getDeclaredMethod("createNoiseChunk", RandomState.class, DensityVolume.class, ContextMap.class);
      createNoiseChunk.setAccessible(true);
      carvingMask = NoiseBasedChunkGenerator.class.getDeclaredMethod("generateCarvingMask", ChunkAccess.class, Blender.class, RandomState.class,
          WorldGenRegion.class, NoiseBiomeResolver.class, LevelHeightAccessor.class, VerticalAnchor.Context.class);
      carvingMask.setAccessible(true);
    }

    /** The noise fills the generator's bounds within the chunk's. */
    NoiseChunk noiseChunk(ChunkPos pos, Beardifier beard) throws ReflectiveOperationException {
      var noise = settings.noiseSettings().clampToHeightAccessor(heights);
      var volume = new DensityVolume(16, noise.height(), 16, pos.getMinBlockX(), noise.minY(), pos.getMinBlockZ());
      var fields = beard == null ? ContextMap.EMPTY : ContextMap.builder().set(Beardifier.CONTEXT_KEY, beard).build();
      return (NoiseChunk) createNoiseChunk.invoke(generator, state, volume, fields);
    }

    /** The per-block biomes of status `biomes`, from the chunks' quart biomes. */
    void biomes(ProtoChunk chunk, NoiseBiomeResolver resolver) {
      chunk.fillBiomes(new BiomeManager(resolver, BiomeManager.obfuscateSeed(state.seed())));
      chunk.setPersistedStatus(ChunkStatus.BIOMES);
    }

    /** The noise columns alone: fluids, and stone where the terrain is solid. */
    void noise(ProtoChunk chunk, NoiseChunk noiseChunk) {
      var volume = noiseChunk.volume();
      var cursor = new BlockPos.MutableBlockPos();
      for (int x = 0; x < volume.sizeX(); x++) {
        for (int z = 0; z < volume.sizeZ(); z++) {
          var column = noiseChunk.prepareColumn(x, z);
          for (int y = 0; y <= column.topIndexY(); y++) {
            var block = column.getBlockForIndex(y);
            if (block == NoiseColumn.AIR) continue;
            cursor.set(volume.blockX(x), column.blockY(y), volume.blockZ(z));
            chunk.setBlockState(cursor, block == NoiseColumn.SOLID ? Blocks.STONE.defaultBlockState() : block);
            if (column.scheduleFluidUpdateForIndex(y)) chunk.markPosForPostProcessing(cursor);
          }
        }
      }
    }

    /** The material rules, surface extensions and (when asked) carvers over the noise columns. */
    void fill(ProtoChunk chunk, NoiseChunk noiseChunk, boolean carve) throws ReflectiveOperationException {
      var climate = settings.noiseRouter().createClimateSampler(noiseChunk.cachingSamplers());
      var biomes = generator.getBiomeSource().createResolver(climate);
      var mask = !carve ? null : (CarvingMask) carvingMask.invoke(generator, chunk, Blender.empty(), state, null, biomes,
          chunk.getHeightAccessorForGeneration(), state.verticalAnchors());
      new ChunkTerrainBuilder(state, noiseChunk.cachingSamplers(), noiseChunk.volumeWithBlocks(), settings.materialRule().value(), chunk,
          chunk.collectBiomesInPalette(new HashSet<>())).fillChunk(chunk, noiseChunk, mask);
    }

    /** `buildTerrain` of a chunk with its biomes. */
    void terrain(ProtoChunk chunk, Beardifier beard) throws ReflectiveOperationException {
      try (var noiseChunk = noiseChunk(chunk.getPos(), beard)) {
        fill(chunk, noiseChunk, true);
      }
    }
  }

  /** A built chunk's heightmaps, the terrain's copied from the final ones. */
  static void heightmaps(ProtoChunk chunk) {
    Heightmap.primeHeightmaps(chunk, ChunkStatus.FINAL_HEIGHTMAPS);
    Heightmap.copyHeightmap(chunk, Heightmap.Types.WORLD_SURFACE, Heightmap.Types.WORLD_SURFACE_WG);
    Heightmap.copyHeightmap(chunk, Heightmap.Types.OCEAN_FLOOR, Heightmap.Types.OCEAN_FLOOR_WG);
  }

  /** A chunk's state ids, run-length encoded in volume order, and its fluid post-processing marks. */
  static JsonObject row(ProtoChunk chunk, long seed, String settings, ChunkPos pos, int minY, int height, long[] blocks) {
    var runs = new JsonArray();
    int last = -1, count = 0;
    var cursor = new BlockPos.MutableBlockPos();
    for (int z = 0; z < 16; z++)
      for (int x = 0; x < 16; x++)
        for (int y = 0; y < height; y++) {
          int id = Block.getId(chunk.getBlockState(cursor.set(pos.getMinBlockX() + x, minY + y, pos.getMinBlockZ() + z)));
          if (id != last && count > 0) {
            runs.add(last);
            runs.add(count);
            count = 0;
          }
          last = id;
          count++;
          blocks[0]++;
        }
    runs.add(last);
    runs.add(count);
    var updates = new TreeSet<String>();
    var lists = chunk.getPostProcessing();
    for (int i = 0; i < lists.length; i++) {
      if (lists[i] == null) continue;
      for (short packed : lists[i]) {
        var p = ProtoChunk.unpackOffsetCoordinates(packed, chunk.getSectionYFromSectionIndex(i), pos);
        updates.add(p.getX() + "," + p.getY() + "," + p.getZ());
      }
    }
    var row = new JsonObject();
    row.addProperty("seed", Long.toString(seed));
    row.addProperty("settings", settings);
    row.addProperty("x", pos.x());
    row.addProperty("z", pos.z());
    row.add("runs", runs);
    row.add("fluid_updates", new Gson().toJsonTree(updates));
    return row;
  }

  /** The biomes of a chunk's blocks from the bottom, run-length encoded with X fastest, then Z, then Y. */
  static JsonArray biomeRuns(ProtoChunk chunk) {
    var runs = new JsonArray();
    String last = null;
    int count = 0;
    for (var section : chunk.getSections())
      for (int i = 0; i < 4096; i++) {
        var biome = section.getBiomes().get(i & 15, i >> 8, i >> 4 & 15).unwrapKey().orElseThrow().identifier().toString();
        if (!biome.equals(last) && last != null) {
          runs.add(last);
          runs.add(count);
          count = 0;
        }
        last = biome;
        count++;
      }
    runs.add(last);
    runs.add(count);
    return runs;
  }

  /**
   * A chunk's biomes (sections from the bottom, each in index order y, z, x)
   * as chunk generation fills them, from a fresh lookup history.
   */
  @SuppressWarnings("unchecked")
  static Holder<Biome>[] chunkBiomes(RandomState state, String source, HolderGetter<Biome> lookup, ChunkPos pos, int minY,
      int height) {
    int sections = height / 16;
    var out = (Holder<Biome>[]) new Holder[sections * 64];
    var climate = state.createClimateSampler(SamplerContext.builder().enableCaches().build());
    if (source.equals("end")) {
      var resolver = TheEndBiomeSource.create(lookup).createResolver(climate);
      for (int s = 0; s < sections; s++)
        for (int x = 0; x < 4; x++)
          for (int y = 0; y < 4; y++)
            for (int z = 0; z < 4; z++)
              out[s * 64 + (y * 4 + z) * 4 + x] = resolver.getNoiseBiome(pos.x() * 4 + x, (minY >> 2) + s * 4 + y, pos.z() * 4 + z);
      return out;
    }
    var preset = source.equals("nether") ? MultiNoiseBiomeSourceParameterList.Preset.NETHER : MultiNoiseBiomeSourceParameterList.Preset.OVERWORLD;
    var parameters = PRESETS.computeIfAbsent(preset, p -> MultiNoiseBiomeSourceParameterList.knownPresets().get(p));
    resetHistory(parameters);
    var volume = new DensityVolume(4, height / 4, 4, pos.getMinBlockX(), minY, pos.getMinBlockZ(), 4, 4, 4);
    var bound = List.of(climate.temperature(), climate.humidity(), climate.continentalness(), climate.erosion(), climate.depth(), climate.weirdness());
    var buffers = new ArrayList<DensityBuffer>();
    for (var sampler : bound) {
      var buffer = DensityBuffer.createUnpooled(volume.size());
      sampler.sampleVolume(buffer, volume);
      buffers.add(buffer);
    }
    for (int s = 0; s < sections; s++)
      for (int x = 0; x < 4; x++)
        for (int y = 0; y < 4; y++)
          for (int z = 0; z < 4; z++) {
            int i = volume.indexUnchecked(x, s * 4 + y, z);
            var target = Climate.target(buffers.get(0).get(i), buffers.get(1).get(i), buffers.get(2).get(i),
                buffers.get(3).get(i), buffers.get(4).get(i), buffers.get(5).get(i));
            out[s * 64 + (y * 4 + z) * 4 + x] = lookup.getOrThrow(parameters.findValue(target));
          }
    return out;
  }

  static final Map<MultiNoiseBiomeSourceParameterList.Preset, Climate.ParameterList<ResourceKey<Biome>>> PRESETS = new HashMap<>();

  static void bench(Path out, String dimension, int x0, int z0) throws Exception {
    var factory = ChunkOracle.factory();
    var lookup = VanillaRegistries.createWorldLookup();
    var biomeLookup = lookup.lookupOrThrow(Registries.BIOME);
    var key = switch (dimension) {
      case "nether" -> NoiseGeneratorSettings.NETHER;
      case "end" -> NoiseGeneratorSettings.END;
      default -> NoiseGeneratorSettings.OVERWORLD;
    };
    var holder = lookup.lookupOrThrow(Registries.NOISE_SETTINGS).getOrThrow(key);
    var settings = holder.value();
    long seed = 20261020L;
    var state = RandomState.createForTesting(lookup.lookupOrThrow(Registries.NOISE), seed, settings);
    BiomeSource biomeSource = switch (dimension) {
      case "end" -> TheEndBiomeSource.create(biomeLookup);
      case "nether" -> MultiNoiseBiomeSource.createFromList(freshList(MultiNoiseBiomeSourceParameterList.Preset.NETHER, biomeLookup));
      default -> MultiNoiseBiomeSource.createFromList(freshList(MultiNoiseBiomeSourceParameterList.Preset.OVERWORLD, biomeLookup));
    };
    var generator = new NoiseBasedChunkGenerator(biomeSource, holder);
    int minY = settings.noiseSettings().minY(), height = settings.noiseSettings().height();
    var heights = LevelHeightAccessor.create(minY, height);
    var chunks = new ArrayList<ChunkPos>();
    for (int x = x0; x < x0 + 8; x++) for (int z = z0; z < z0 + 8; z++) chunks.add(new ChunkPos(x, z));
    var steps = new Steps(generator, state, heights);
    var columns = new HashMap<ChunkPos, Holder<Biome>[]>();
    var resolver = resolver(p -> columns.computeIfAbsent(p, q -> chunkBiomes(state, dimension, biomeLookup, q, minY, height)), minY, height);
    var fillPasses = new JsonArray();
    var terrainPasses = new JsonArray();
    for (int pass = 0; pass < 18; pass++) {
      long start = System.nanoTime();
      for (var pos : chunks) {
        var chunk = new ProtoChunk(pos, UpgradeData.EMPTY, heights, factory, null);
        try (var noiseChunk = steps.noiseChunk(pos, null)) {
          steps.noise(chunk, noiseChunk);
        }
      }
      long fill = System.nanoTime() - start;
      var protos = new ArrayList<ProtoChunk>();
      for (var pos : chunks) {
        var chunk = new ProtoChunk(pos, UpgradeData.EMPTY, heights, factory, null);
        steps.biomes(chunk, resolver);
        protos.add(chunk);
      }
      start = System.nanoTime();
      for (var chunk : protos) steps.terrain(chunk, null);
      long terrain = System.nanoTime() - start;
      if (pass >= 8) {
        fillPasses.add(fill);
        terrainPasses.add(terrain);
      }
    }
    var result = new JsonObject();
    var list = new JsonArray();
    for (var pos : chunks) { var p = new JsonArray(); p.add(pos.x()); p.add(pos.z()); list.add(p); }
    result.add("chunks", list);
    result.addProperty("dimension", dimension);
    result.addProperty("noise_settings", key.identifier().toString());
    result.addProperty("biome_source", dimension.equals("end") ? "minecraft:the_end" : "minecraft:" + dimension);
    result.addProperty("height", height);
    result.add("vanilla_fill_ns", fillPasses);
    result.add("vanilla_terrain_ns", terrainPasses);
    result.addProperty("java", System.getProperty("java.vm.name") + " " + System.getProperty("java.version"));
    Files.writeString(out, new Gson().toJson(result));
    System.out.println("PASS: vanilla noise fill and terrain timings for 64 " + dimension + " chunks");
  }

  /** A preset's parameter list whose every lookup starts from a fresh lookup history. */
  static Climate.ParameterList<Holder<Biome>> freshList(MultiNoiseBiomeSourceParameterList.Preset preset, HolderGetter<Biome> lookup) {
    var values = new ArrayList<com.mojang.datafixers.util.Pair<Climate.ParameterPoint, Holder<Biome>>>();
    for (var pair : MultiNoiseBiomeSourceParameterList.knownPresets().get(preset).values()) {
      values.add(com.mojang.datafixers.util.Pair.of(pair.getFirst(), lookup.getOrThrow(pair.getSecond())));
    }
    return new FreshList<>(values);
  }

  static class FreshList<T> extends Climate.ParameterList<T> {
    FreshList(List<com.mojang.datafixers.util.Pair<Climate.ParameterPoint, T>> values) {
      super(values);
    }

    @Override
    public T findValue(Climate.TargetPoint target) {
      resetHistory(this);
      return super.findValue(target);
    }
  }

  /** Vanilla keeps a parameter list's last lookup result per thread; this forgets it. */
  static void resetHistory(Climate.ParameterList<?> list) {
    try {
      var index = Climate.ParameterList.class.getDeclaredField("index");
      index.setAccessible(true);
      var tree = index.get(list);
      var last = tree.getClass().getDeclaredField("lastResult");
      last.setAccessible(true);
      ((ThreadLocal<?>) last.get(tree)).remove();
    } catch (ReflectiveOperationException e) {
      throw new IllegalStateException(e);
    }
  }
}
