import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import java.util.zip.CRC32;
import net.minecraft.core.*;
import net.minecraft.core.component.DataComponents;
import net.minecraft.core.registries.*;
import net.minecraft.nbt.*;
import net.minecraft.world.entity.EquipmentSlot;
import net.minecraft.world.item.*;
import net.minecraft.world.item.component.MapDecorations;
import net.minecraft.world.level.*;
import net.minecraft.world.level.biome.*;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.chunk.*;
import net.minecraft.world.level.chunk.storage.*;
import net.minecraft.world.level.dimension.*;
import net.minecraft.world.level.levelgen.*;
import net.minecraft.world.level.levelgen.densityfunction.SamplerContext;
import net.minecraft.world.level.saveddata.maps.*;
import net.minecraft.world.ticks.ProtoChunkTicks;

/**
 * Maps (VMC-051d1).
 *
 * `facts OUT`: every map decoration type and whether a map counts it against its limit.
 * `draw CHUNKS OUT`: what `MapItem.update` draws over a ChunkOracle world. A square of its
 * full chunks, with some columns changed (`edits`: water of every depth, any state on top, empty
 * columns), repeats in every direction. Players walk over it with maps of every scale, in the
 * overworld and under the Nether's ceiling; after each tick the CRC of the map's colours, and at
 * the end the colours.
 * `marks OUT`: players with the same map move, turn, hide and drop it, with a rest after every
 * few ticks: the marks on the map after each tick, the packets the players get, and what the map
 * saves.
 * `outline OUT`: the land and water `MapItem.renderBiomePreviewMap` puts on an explorer map, for
 * maps of every scale over the overworld of several seeds (VMC-051d4).
 */
public class MapOracle {
  static class MapLevel extends HangingOracle.Wall {
    Map<Long, Tile> tiles; int x, z, size; DimensionType type; MapItemSavedData data; BiomeManager biomes;
    public BiomeManager getBiomeManager() { return biomes; }
    public Holder<Biome> getBiome(BlockPos pos) { return biomes.getBiome(pos); }
    public int getSeaLevel() { return 63; }
    public MapItemSavedData getMapData(MapId id) { return data; }
    public LevelChunk getChunk(int cx, int cz) {
      return tiles.get(ChunkPos.pack(x + Math.floorMod(cx - x, size), z + Math.floorMod(cz - z, size)));
    }
    public DimensionType dimensionType() { return type; }
  }
  static class Tile extends LevelChunk {
    ProtoChunk of;
    private Tile() { super(null, null); }
    public boolean isEmpty() { return false; }
    public int getHeight(Heightmap.Types type, int x, int z) { return of.getHeight(type, x, z); }
    public BlockState getBlockState(BlockPos p) { return of.getBlockState(p); }
  }

  static MapLevel level;
  static HolderLookup.Provider lookup;

  static MapLevel level(net.minecraft.resources.ResourceKey<Level> dimension, net.minecraft.resources.ResourceKey<DimensionType> type) throws Exception {
    var l = MobAiOracle.probe(MapLevel.class, lookup, HangingOracle.registries, null);
    l.sources = HangingOracle.level.sources;
    MobAiOracle.setFinal(Level.class, "dimension", l, dimension);
    l.type = lookup.lookupOrThrow(Registries.DIMENSION_TYPE).getOrThrow(type).value();
    return l;
  }

  static JsonObject facts() throws Exception {
    var out = new JsonObject(); var types = new JsonObject();
    out.addProperty("version", net.minecraft.SharedConstants.getCurrentVersion().id());
    out.addProperty("server_sha1", VersionMetadata.serverSha1());
    BuiltInRegistries.MAP_DECORATION_TYPE.entrySet().stream().sorted(Comparator.comparing(e -> e.getKey().identifier().toString()))
        .forEach(e -> types.addProperty(e.getKey().identifier().toString(), e.getValue().trackCount()));
    out.add("counted_decorations", types); return out;
  }

  // ---- draw ----

  static long key(int x, int z) { return ChunkPos.pack(x, z); }

  static void load(JsonArray rows, JsonObject out) throws Exception {
    var factory = ChunkOracle.factory();
    var full = new HashMap<Long, JsonObject>();
    for (var e : rows) { var row = e.getAsJsonObject(); if (row.has("sections")) full.put(key(row.get("x").getAsInt(), row.get("z").getAsInt()), row); }
    int size = 16, x = 0, z = 0;
    search:
    for (; size > 4; size--)
      for (var row : full.values()) {
        x = row.get("x").getAsInt(); z = row.get("z").getAsInt(); boolean all = true;
        for (int i = 0; i < size * size && all; i++) all = full.containsKey(key(x + i % size, z + i / size));
        if (all) break search;
      }
    if (size < 8) throw new AssertionError("no square of full chunks");
    var info = new RegionStorageInfo("oracle", Level.OVERWORLD, "chunk"); var copies = Files.createTempDirectory("valimc-maps");
    var regions = new HashMap<String, RegionFile>(); var tiles = new HashMap<Long, Tile>();
    for (int i = 0; i < size * size; i++) {
      var pos = new ChunkPos(x + i % size, z + i / size); var path = Path.of(full.get(pos.pack()).get("path").getAsString());
      var region = regions.get(path.toString());
      if (region == null) {
        var dir = copies.resolve(Integer.toString(regions.size())); Files.createDirectories(dir);
        Files.copy(path, dir.resolve(path.getFileName()));
        region = new RegionFile(info, dir.resolve(path.getFileName()), dir, false); regions.put(path.toString(), region);
      }
      CompoundTag tag; try (var stream = region.getChunkDataInputStream(pos)) { tag = NbtIo.read(stream); }
      var sections = new LevelChunkSection[24];
      for (int s = 0; s < 24; s++) sections[s] = new LevelChunkSection(factory);
      for (var s : SerializableChunkData.parse(ChunkOracle.HEIGHT, factory, tag).sectionData())
        if (s.chunkSection() != null && s.y() >= -4 && s.y() < 20) sections[s.y() + 4] = s.chunkSection();
      var tile = (Tile)MobAiOracle.unsafe.allocateInstance(Tile.class);
      tile.of = new ProtoChunk(pos, UpgradeData.EMPTY, sections, new ProtoChunkTicks<>(), new ProtoChunkTicks<>(), ChunkOracle.HEIGHT, factory, null);
      tiles.put(pos.pack(), tile);
    }
    for (var region : regions.values()) region.close();
    edits(tiles, x, z, size, out);
    var area = new JsonArray(); area.add(x); area.add(z); area.add(size); out.add("area", area);
    level.tiles = tiles; level.x = x; level.z = z; level.size = size;
  }

  static void edits(Map<Long, Tile> tiles, int cx, int cz, int size, JsonObject out) {
    var random = new Random(51); var edits = new JsonArray(); var seen = new HashSet<Long>();
    int states = Block.BLOCK_STATE_REGISTRY.size(); var air = Blocks.AIR.defaultBlockState();
    for (int n = 0; n < 6000; n++) {
      int x = cx * 16 + random.nextInt(size * 16), z = cz * 16 + random.nextInt(size * 16);
      if (!seen.add(key(x, z))) continue;
      var chunk = tiles.get(key(x >> 4, z >> 4)).of; int top = 319;
      while (top > -64 && chunk.getBlockState(new BlockPos(x, top, z)).isAir()) top--;
      var put = new Object() { void at(int y, BlockState s) {
        chunk.getSections()[(y + 64) >> 4].setBlockState(x & 15, y & 15, z & 15, s, false);
        var a = new JsonArray(); a.add(x); a.add(y); a.add(z); a.add(Block.getId(s)); edits.add(a);
      } };
      switch (random.nextInt(7)) {
        case 0 -> put.at(top, Block.stateById(random.nextInt(states)));
        case 1, 2 -> { int depth = 1 + random.nextInt(14); for (int i = 0; i < depth; i++) put.at(top - i, Blocks.WATER.defaultBlockState()); }
        case 3 -> { for (int i = random.nextInt(4); i >= 0; i--) put.at(top + 1 + i, Block.stateById(random.nextInt(states))); }
        case 4 -> { put.at(top + 1, Blocks.WATER.defaultBlockState()); put.at(top + 2, Block.stateById(random.nextInt(states))); }
        case 5 -> { put.at(top, Blocks.LAVA.defaultBlockState()); put.at(top + 1, Blocks.GLASS.defaultBlockState()); }
        case 6 -> {
          if (random.nextInt(8) != 0) continue;
          for (int y = top; y >= -64; y--) put.at(y, air);
          for (int i = random.nextInt(4); i > 0; i--) put.at(-65 + i, Block.stateById(random.nextInt(states)));
        }
      }
    }
    out.add("edits", edits);
  }

  static String hex(byte[] bytes) { return HexFormat.of().formatHex(bytes); }

  static JsonObject scene(int n, MapLevel in, boolean ceiling) {
    var random = new Random(900 + n); var o = new JsonObject();
    int scale = n % 5; var start = new double[]{level.x * 16 + random.nextDouble() * 6000 - 3000, level.z * 16 + random.nextDouble() * 6000 - 3000};
    var data = MapItemSavedData.createFresh(start[0], start[1], (byte)scale, true, false, in.dimension());
    // Near the map's edge or its middle, or beyond it.
    int reach = 64 << scale; double x = data.centerX + (random.nextDouble() * 2.4 - 1.2) * reach, z = data.centerZ + (random.nextDouble() * 2.4 - 1.2) * reach;
    o.addProperty("scale", scale); o.addProperty("ceiling", ceiling); o.addProperty("x", data.centerX); o.addProperty("z", data.centerZ);
    var from = new JsonArray(); from.add(start[0]); from.add(start[1]); o.add("from", from);
    var player = new MobAiOracle.Fighter(in, 1, GameType.SURVIVAL); var ticks = new JsonArray();
    for (int t = 0; t < 24; t++) {
      player.setPos(x, 80, z); ((MapItem)Items.FILLED_MAP).update(in, player, data);
      var crc = new CRC32(); crc.update(data.colors);
      var row = new JsonArray(); row.add(x); row.add(z); row.add(crc.getValue()); ticks.add(row);
      x += (random.nextDouble() - 0.5) * 8; z += (random.nextDouble() - 0.5) * 8;
    }
    o.add("ticks", ticks); o.addProperty("colours", hex(data.colors)); return o;
  }

  // ---- marks ----

  @SuppressWarnings("unchecked")
  static JsonObject marks(int n) throws Exception {
    var random = new Random(4000 + n); var o = new JsonObject();
    boolean nether = n % 4 == 3, hiding = n % 5 == 4; int scale = random.nextInt(5);
    var in = nether ? level(Level.NETHER, BuiltinDimensionTypes.NETHER) : level;
    var data = MapItemSavedData.createFresh(random.nextInt(4000) - 2000, random.nextInt(4000) - 2000, (byte)scale, random.nextInt(8) != 0, random.nextInt(3) == 0, in.dimension());
    o.addProperty("dimension", in.dimension().identifier().toString()); o.addProperty("x", data.centerX); o.addProperty("z", data.centerZ); o.addProperty("scale", scale);
    var saved = (CompoundTag)MapItemSavedData.CODEC.encodeStart(NbtOps.INSTANCE, data).getOrThrow();
    o.addProperty("tracking", saved.getBooleanOr("trackingPosition", true)); o.addProperty("unlimited", saved.getBooleanOr("unlimitedTracking", false)); o.addProperty("hiding", hiding);
    int reach = 64 << scale; var id = new MapId(n * 77); in.data = data;
    var players = new ArrayList<MobAiOracle.Fighter>();
    for (int i = 0; i <= n % 3 + (hiding ? 1 : 0); i++) players.add(new MobAiOracle.Fighter(in, i + 1, GameType.SURVIVAL));
    var types = BuiltInRegistries.MAP_DECORATION_TYPE; var ticks = new JsonArray(); var at = new HashMap<Integer, double[]>();
    var stacks = new HashMap<Integer, ItemStack>();
    for (int t = 0; t < 64; t++) {
      in.time = 1000 + t * 7L; var row = new JsonObject(); var rows = new JsonArray(); row.addProperty("time", in.time);
      for (int i = 0; i < players.size(); i++) {
        var p = players.get(i); var was = at.get(i); var inventory = p.getInventory(); boolean rests = t % 16 > 6;
        if (rests) {}
        else if (was == null || random.nextInt(9) == 0) {
          // On the map, just off it, or far off.
          double far = new double[]{0.9, 1.3, 6.0}[random.nextInt(3)];
          was = new double[]{data.centerX + (random.nextDouble() * 2 - 1) * far * reach, data.centerZ + (random.nextDouble() * 2 - 1) * far * reach, random.nextDouble() * 1000 - 500};
        } else if (random.nextInt(3) == 0) was = new double[]{was[0] + random.nextDouble() * 4 - 2, was[1] + random.nextDouble() * 4 - 2, was[2] + random.nextDouble() * 60 - 30};
        at.put(i, was); p.setPos(was[0], 70, was[1]); p.setYRot((float)was[2]);
        if (t == 0 || !rests && random.nextInt(12) == 0) {
          inventory.clearContent(); stacks.remove(i);
          if (t == 0 || random.nextBoolean()) {
            var stack = new ItemStack(Items.FILLED_MAP); stack.set(DataComponents.MAP_ID, id);
            if (random.nextInt(3) == 0) {
              var marks = MapDecorations.EMPTY;
              for (int m = random.nextInt(3); m >= 0; m--)
                marks = marks.withDecoration("mark" + random.nextInt(4), new MapDecorations.Entry(types.get(random.nextInt(types.size())).orElseThrow(),
                    data.centerX + (random.nextDouble() * 3 - 1.5) * reach, data.centerZ + (random.nextDouble() * 3 - 1.5) * reach, random.nextFloat() * 360));
              stack.set(DataComponents.MAP_DECORATIONS, marks);
            }
            stacks.put(i, stack); inventory.setItem(5, stack);
          }
          if (hiding && random.nextInt(2) == 0) inventory.setItem(39, new ItemStack(Items.CARVED_PUMPKIN));
        }
        var r = new JsonObject(); r.addProperty("x", was[0]); r.addProperty("z", was[1]); r.addProperty("yaw", p.getYRot());
        r.addProperty("carries", stacks.containsKey(i)); r.addProperty("hidden", !inventory.getItem(39).isEmpty());
        if (stacks.containsKey(i)) r.addProperty("stack", HangingOracle.hex((CompoundTag)ItemStack.CODEC.encodeStart(HangingOracle.registries.createSerializationContext(NbtOps.INSTANCE), stacks.get(i)).getOrThrow()));
        rows.add(r);
      }
      for (int i = 0; i < players.size(); i++) {
        if (!stacks.containsKey(i)) continue;
        var p = players.get(i); ((MapItem)Items.FILLED_MAP).inventoryTick(stacks.get(i), in, p, null);
        var packet = data.getUpdatePacket(id, p); if (packet == null) continue;
        var b = HangingOracle.buffer(); net.minecraft.network.protocol.game.ClientboundMapItemDataPacket.STREAM_CODEC.encode(b, (net.minecraft.network.protocol.game.ClientboundMapItemDataPacket)packet);
        rows.get(i).getAsJsonObject().addProperty("packet", HangingOracle.hex(b));
      }
      var all = new JsonObject();
      ((Map<String, MapDecoration>)MobAiOracle.field(MapItemSavedData.class, "decorations").get(data)).forEach((key, d) -> {
        var a = new JsonArray(); a.add(types.getKey(d.type().value()).toString()); a.add(d.x()); a.add(d.y()); a.add(d.rot()); all.add(key, a);
      });
      row.add("marks", all); row.add("players", rows); ticks.add(row);
    }
    o.addProperty("id", id.id()); o.add("ticks", ticks);
    o.addProperty("saved", HangingOracle.hex((CompoundTag)MapItemSavedData.CODEC.encodeStart(HangingOracle.registries.createSerializationContext(NbtOps.INSTANCE), data).getOrThrow()));
    return o;
  }

  // ---- outline ----

  /** The biomes' tags, as a server's data pack binds them. */
  static void biomeTags() throws Exception {
    var biomes = lookup.lookupOrThrow(Registries.BIOME); var bound = new HashMap<Holder<Biome>, List<net.minecraft.tags.TagKey<Biome>>>();
    try (var resources = new net.minecraft.server.packs.resources.MultiPackResourceManager(net.minecraft.server.packs.PackType.SERVER_DATA, List.of(net.minecraft.server.packs.repository.ServerPacksSource.createVanillaPackSource().fullResources()))) {
      var tags = net.minecraft.tags.TagLoader.loadTagsForRegistry(resources, Registries.BIOME, (id, required) -> biomes.get(net.minecraft.resources.ResourceKey.create(Registries.BIOME, id)));
      tags.forEach((tag, holders) -> holders.forEach(h -> bound.computeIfAbsent(h, x -> new ArrayList<>()).add(tag)));
    }
    var bind = Holder.Reference.class.getDeclaredMethod("bindTags", Collection.class); bind.setAccessible(true);
    for (var h : biomes.listElements().toList()) bind.invoke(h, bound.getOrDefault(h, List.of()));
  }

  static JsonObject outline(int n) throws Exception {
    long seed = 7919L * (n / 5) + 11; var random = new Random(77 + n); var o = new JsonObject();
    var settings = lookup.lookupOrThrow(Registries.NOISE_SETTINGS).getOrThrow(NoiseGeneratorSettings.OVERWORLD).value();
    var state = RandomState.createForTesting(lookup.lookupOrThrow(Registries.NOISE), seed, settings);
    var source = MultiNoiseBiomeSource.createFromList(TerrainOracle.freshList(MultiNoiseBiomeSourceParameterList.Preset.OVERWORLD, lookup.lookupOrThrow(Registries.BIOME)));
    var resolver = source.createResolver(state.createClimateSampler(SamplerContext.builder().build()));
    var in = level(Level.OVERWORLD, BuiltinDimensionTypes.OVERWORLD);
    in.biomes = new BiomeManager(resolver::getNoiseBiome, BiomeManager.obfuscateSeed(seed));
    var data = MapItemSavedData.createFresh(random.nextInt(60000) - 30000, random.nextInt(60000) - 30000, (byte)(n % 5), true, true, Level.OVERWORLD);
    in.data = data; var stack = new ItemStack(Items.FILLED_MAP); stack.set(DataComponents.MAP_ID, new MapId(0));
    MapItem.renderBiomePreviewMap(in, stack);
    o.addProperty("seed", seed); o.addProperty("x", data.centerX); o.addProperty("z", data.centerZ); o.addProperty("scale", n % 5);
    o.addProperty("colours", hex(data.colors)); return o;
  }

  public static void main(String[] args) throws Exception {
    HangingOracle.boot(); lookup = AnimalOracle.boot(); level = level(Level.OVERWORLD, BuiltinDimensionTypes.OVERWORLD);
    var out = new JsonObject(); var path = Path.of(args[args.length - 1]);
    if (args[0].equals("facts")) out = facts();
    else if (args[0].equals("draw")) {
      load(JsonParser.parseString(Files.readString(Path.of(args[1]))).getAsJsonObject().getAsJsonArray("chunks"), out);
      var nether = level(Level.NETHER, BuiltinDimensionTypes.NETHER); nether.tiles = level.tiles; nether.x = level.x; nether.z = level.z; nether.size = level.size;
      var scenes = new JsonArray(); for (int n = 0; n < 40; n++) scenes.add(n % 8 == 7 ? scene(n, nether, true) : scene(n, level, false));
      out.add("scenes", scenes);
    } else if (args[0].equals("outline")) {
      biomeTags();
      var scenes = new JsonArray(); for (int n = 0; n < 20; n++) scenes.add(outline(n)); out.add("scenes", scenes);
    } else { var scenes = new JsonArray(); for (int n = 0; n < 60; n++) scenes.add(marks(n)); out.add("scenes", scenes); }
    Files.writeString(path, (args[0].equals("facts") ? new GsonBuilder().setPrettyPrinting().create().toJson(out) + "\n" : new Gson().toJson(out)));
    System.out.println("PASS: maps " + args[0]);
  }
}
