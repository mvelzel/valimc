import com.google.gson.*;
import java.lang.reflect.*;
import java.nio.file.*;
import java.util.*;
import java.util.function.Predicate;
import net.minecraft.SharedConstants;
import net.minecraft.core.*;
import net.minecraft.core.registries.*;
import net.minecraft.server.Bootstrap;
import net.minecraft.server.level.*;
import net.minecraft.server.packs.*;
import net.minecraft.server.packs.repository.ServerPacksSource;
import net.minecraft.server.packs.resources.MultiPackResourceManager;
import net.minecraft.sounds.*;
import net.minecraft.tags.*;
import net.minecraft.world.effect.*;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.player.Player;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.entity.BeaconBlockEntity;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.levelgen.Heightmap;
import net.minecraft.world.phys.*;

/**
 * Beacons (VMC-045b1): `BeaconBlockEntity.tick` over random pyramids and
 * columns until its look at game tick 80 (the levels, whether it worked, its
 * effects on players around it), and `validateEffects` for every choice.
 */
public class BeaconOracle {
  static final BlockPos AT = new BlockPos(8, 70, 8);
  static final int MIN = -64, HEIGHT = 384;

  static class Level extends ServerLevel {
    Map<BlockPos,BlockState> blocks; long time; List<P> players; List<String> sounds; AABB seen;
    private Level() { super(null,null,null,null,null,null,false,0L,List.of(),false); }
    public BlockState getBlockState(BlockPos p) { return blocks.getOrDefault(p, Blocks.AIR.defaultBlockState()); }
    public int getHeight(Heightmap.Types type, int x, int z) {
      int top = MIN;
      for (var e : blocks.entrySet()) if (e.getKey().getX() == x && e.getKey().getZ() == z && !e.getValue().isAir()) top = Math.max(top, e.getKey().getY() + 1);
      return top;
    }
    public int getHeight() { return HEIGHT; }
    public int getMinY() { return MIN; }
    public long getGameTime() { return time; }
    public boolean isClientSide() { return false; }
    public void playSound(Entity except, BlockPos pos, SoundEvent sound, SoundSource source, float volume, float pitch) { sounds.add(sound.location().toString()); }
    @SuppressWarnings("unchecked")
    public <T extends Entity> List<T> getEntitiesOfClass(Class<T> type, AABB box) {
      if (type == ServerPlayer.class) { seen = box; return List.of(); }
      return (List<T>)players.stream().filter(p -> p.box.intersects(box)).toList();
    }
  }

  static class P extends Player {
    AABB box; List<MobEffectInstance> effects;
    private P() { super(null, null); }
    public net.minecraft.world.level.GameType gameMode() { return net.minecraft.world.level.GameType.SURVIVAL; }
    public boolean addEffect(MobEffectInstance e, Entity source) { effects.add(e); return true; }
  }

  static JsonArray box(AABB b) { var a = new JsonArray(); for (double v : new double[]{b.minX,b.minY,b.minZ,b.maxX,b.maxY,b.maxZ}) a.add(v); return a; }
  static JsonArray cell(BlockPos p) { var a = new JsonArray(); a.add(p.getX()); a.add(p.getY()); a.add(p.getZ()); return a; }
  static Object field(Object o, String name) throws Exception { var f = BeaconBlockEntity.class.getDeclaredField(name); f.setAccessible(true); return f.get(o); }
  static void field(Object o, String name, Object v) throws Exception { var f = BeaconBlockEntity.class.getDeclaredField(name); f.setAccessible(true); f.set(o, v); }

  public static void main(String[] args) throws Exception {
    SharedConstants.tryDetectVersion(); Bootstrap.bootStrap();
    try (var resources = new MultiPackResourceManager(PackType.SERVER_DATA, List.of(ServerPacksSource.createVanillaPackSource().fullResources()))) {
      var tags = TagLoader.loadTagsForRegistry(resources, Registries.BLOCK, (id, required) -> BuiltInRegistries.BLOCK.get(id));
      var bind = Holder.Reference.class.getDeclaredMethod("bindTags", Collection.class); bind.setAccessible(true);
      var byBlock = new HashMap<Holder<?>,Set<TagKey<Block>>>();
      tags.forEach((key, holders) -> holders.forEach(h -> byBlock.computeIfAbsent(h, x -> new HashSet<>()).add(key)));
      for (var h : BuiltInRegistries.BLOCK.listElements().toList()) bind.invoke(h, byBlock.getOrDefault(h, Set.of()));
    }
    var uf = sun.misc.Unsafe.class.getDeclaredField("theUnsafe"); uf.setAccessible(true); var unsafe = (sun.misc.Unsafe)uf.get(null);
    var random = new Random(45_001);
    var out = new JsonObject();

    var effects = new ArrayList<Holder<MobEffect>>(); effects.add(null);
    BuiltInRegistries.MOB_EFFECT.listElements().forEach(effects::add);
    var valid = new JsonArray();
    for (int levels = 0; levels <= 4; levels++) for (var first : effects) for (var second : effects) {
      boolean ok;
      // Vanilla fails where only a second effect of the lower levels is asked for.
      try { ok = BeaconBlockEntity.validateEffects(first, second, levels); } catch (NullPointerException e) { ok = false; }
      if (ok) { var a = new JsonArray(); a.add(levels); a.add(id(first)); a.add(id(second)); valid.add(a); }
    }
    out.add("valid", valid); out.addProperty("effects", effects.size() - 1);

    Block[] bases = {Blocks.IRON_BLOCK, Blocks.GOLD_BLOCK, Blocks.EMERALD_BLOCK, Blocks.DIAMOND_BLOCK, Blocks.NETHERITE_BLOCK};
    Block[] others = {Blocks.STONE, Blocks.AIR, Blocks.COPPER_BLOCK.weathering().unaffected(), Blocks.RAW_IRON_BLOCK};
    Block[] clear = {Blocks.GLASS, Blocks.WATER, Blocks.OAK_LEAVES, Blocks.BEDROCK, Blocks.ICE, Blocks.OAK_SLAB, Blocks.TORCH};
    Block[] opaque = {Blocks.STONE, Blocks.TINTED_GLASS, Blocks.OAK_PLANKS};
    var choices = effects.stream().filter(e -> e == null || BeaconBlockEntity.BEACON_EFFECTS.stream().anyMatch(l -> l.contains(e))).toList();
    var cases = new JsonArray();
    for (int n = 0; n < 160; n++) {
      var level = (Level)unsafe.allocateInstance(Level.class);
      level.blocks = new HashMap<>(); level.sounds = new ArrayList<>(); level.players = new ArrayList<>();
      var c = new JsonObject();
      int low = n % 8 == 7 ? 1 : 0; // near the world's floor
      var at = low == 1 ? new BlockPos(8, MIN + random.nextInt(4), 8) : AT;
      level.blocks.put(at, Blocks.BEACON.defaultBlockState());
      int full = random.nextInt(6);
      var base = new JsonArray();
      for (int step = 1; step <= 4; step++) for (int x = -step; x <= step; x++) for (int z = -step; z <= step; z++) {
        var block = step <= full ? bases[random.nextInt(bases.length)] : random.nextInt(20) == 0 ? others[random.nextInt(others.length)] : bases[random.nextInt(bases.length)];
        var p = at.offset(x, -step, z);
        if (p.getY() < MIN) continue;
        level.blocks.put(p, block.defaultBlockState());
        var row = cell(p); row.add(Block.getId(block.defaultBlockState())); base.add(row);
      }
      c.add("at", cell(at)); c.add("base", base);
      var column = new JsonArray(); int tall = random.nextInt(30); boolean blocked = random.nextInt(3) == 0;
      for (int y = 1; y <= tall; y++) {
        var block = blocked && random.nextInt(tall) == 0 ? opaque[random.nextInt(opaque.length)] : random.nextInt(3) == 0 ? clear[random.nextInt(clear.length)] : Blocks.AIR;
        level.blocks.put(at.above(y), block.defaultBlockState()); column.add(Block.getId(block.defaultBlockState()));
      }
      c.add("column", column);
      var beacon = new BeaconBlockEntity(at, Blocks.BEACON.defaultBlockState());
      field(beacon, "lastCheckY", MIN - 1);
      var first = choices.get(random.nextInt(choices.size())); var second = random.nextBoolean() ? first : choices.get(random.nextInt(choices.size()));
      field(beacon, "primaryPower", first); field(beacon, "secondaryPower", second);
      c.addProperty("primary", id(first)); c.addProperty("secondary", id(second));
      var players = new JsonArray();
      for (int i = 0; i < 12; i++) {
        var p = (P)unsafe.allocateInstance(P.class); p.effects = new ArrayList<>();
        double r = 10 * (1 + random.nextInt(5)) + (random.nextDouble() - .5) * 2.5;
        double x = at.getX() + (random.nextBoolean() ? r : -r + .5), y = at.getY() + (random.nextInt(4) == 0 ? -r : random.nextInt(4) == 0 ? HEIGHT + r : random.nextInt(9)), z = at.getZ() + random.nextInt(9);
        p.box = new AABB(x - .3, y, z - .3, x + .3, y + 1.8, z + .3); level.players.add(p);
      }
      for (level.time = 1; level.time <= 80; level.time++) BeaconBlockEntity.tick(level, at, Blocks.BEACON.defaultBlockState(), beacon);
      for (var p : level.players) {
        var row = new JsonObject(); row.add("box", box(p.box)); var given = new JsonArray();
        for (var e : p.effects) { var a = new JsonArray(); a.add(id(e.getEffect())); a.add(e.getDuration()); a.add(e.getAmplifier()); a.add(e.isAmbient()); a.add(e.isVisible()); a.add(e.showIcon()); given.add(a); }
        row.add("effects", given); players.add(row);
      }
      c.add("players", players); c.addProperty("levels", (int)field(beacon, "levels"));
      c.addProperty("lit", !((List<?>)field(beacon, "beamSections")).isEmpty());
      if (level.seen != null) c.add("seen", box(level.seen));
      var sounds = new JsonArray(); level.sounds.forEach(sounds::add); c.add("sounds", sounds);
      cases.add(c);
    }
    out.add("cases", cases);
    Files.writeString(Path.of(args[0]), out.toString());
  }

  static int id(Holder<MobEffect> e) { return e == null ? -1 : BuiltInRegistries.MOB_EFFECT.getId(e.value()); }
}
