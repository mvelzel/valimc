import com.google.gson.*;
import java.lang.reflect.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.SharedConstants;
import net.minecraft.core.*;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.server.Bootstrap;
import net.minecraft.server.level.*;
import net.minecraft.sounds.*;
import net.minecraft.util.RandomSource;
import net.minecraft.world.InteractionHand;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.item.ItemEntity;
import net.minecraft.world.item.*;
import net.minecraft.world.level.*;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.entity.*;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.block.state.properties.BlockStateProperties;
import net.minecraft.world.level.border.WorldBorder;
import net.minecraft.world.level.material.FluidState;
import net.minecraft.world.phys.*;

/**
 * Vanilla's brushes (VMC-034t).
 *
 * `facts OUT`: each `BrushableBlock` with what it turns into and its sound,
 * the sound of any other block, and how long a brush is used.
 *
 * `cases OUT`: `uses`, every tick of a use of the brush looking at blocks or
 * past them (`BrushItem.onUseTick`): its sound, and whether it lets go; and
 * `digs`, a `BrushableBlockEntity` brushed and left alone by seeded scripts,
 * with its state, side and next tick after each tick, and what comes out.
 */
public class BrushOracle {
  static sun.misc.Unsafe unsafe;
  static RegistryAccess registries;
  static final BlockPos AT = new BlockPos(5, 70, -9);

  static Field field(Class<?> c, String n) throws Exception { var f = c.getDeclaredField(n); f.setAccessible(true); return f; }
  static String bits(double d) { return HexFormat.of().toHexDigits(Double.doubleToRawLongBits(d)); }
  static JsonArray vec(Vec3 v) { var a = new JsonArray(); a.add(bits(v.x)); a.add(bits(v.y)); a.add(bits(v.z)); return a; }
  static String name(Block b) { return BuiltInRegistries.BLOCK.getKey(b).getPath(); }

  static class Probe extends ServerLevel {
    Map<BlockPos, BlockState> blocks; WorldBorder border; long time; Long due; BrushableBlockEntity entity; RandomSource rng; JsonObject seen;
    private Probe() { super(null, null, null, null, null, null, false, 0L, List.of(), false); }
    public BlockState getBlockState(BlockPos p) { return blocks.getOrDefault(p, Blocks.AIR.defaultBlockState()); }
    public FluidState getFluidState(BlockPos p) { return getBlockState(p).getFluidState(); }
    public BlockEntity getBlockEntity(BlockPos p) { return p.equals(AT) ? entity : null; }
    public boolean setBlock(BlockPos p, BlockState s, int flags, int depth) {
      var old = getBlockState(p); blocks.put(p.immutable(), s);
      if (entity != null && s.is(old.getBlock())) { entity.setBlockState(s); s.onPlace(this, p, old, false); }
      return true;
    }
    public void scheduleTick(BlockPos p, Block b, int delay) { if (due == null) due = time + delay; }
    public long getGameTime() { return time; }
    public int getMinY() { return -64; }
    int ids;
    public int getNextEntityId() { return ++ids; }
    public int getHeight() { return 384; }
    public WorldBorder getWorldBorder() { return border; }
    public RandomSource getRandom() { return rng; }
    public RegistryAccess registryAccess() { return registries; }
    public List<Entity> getEntities(Entity except, AABB box, java.util.function.Predicate<? super Entity> what) { return List.of(); }
    public void playSound(Entity except, double x, double y, double z, SoundEvent sound, SoundSource source, float volume, float pitch) {
      seen.addProperty("sound", sound.location() + " " + source.getName() + " " + (except != null) + " " + volume + " " + pitch); seen.add("at", vec(new Vec3(x, y, z)));
    }
    public void levelEvent(Entity except, int type, BlockPos p, int data) { seen.addProperty("event", type + " " + p.toShortString() + " " + data); }
    public boolean addFreshEntity(Entity e) {
      var item = (ItemEntity) e;
      seen.addProperty("count", item.getItem().getCount()); seen.add("item_at", vec(item.position())); seen.add("velocity", vec(item.getDeltaMovement()));
      seen.addProperty("waits", item.hasPickUpDelay()); return true;
    }
  }

  static class User extends ServerPlayer {
    boolean released; ItemStack held;
    private User() { super(null, null, null, null); }

    public void releaseUsingItem() { released = true; }
    public InteractionHand getUsedItemHand() { return InteractionHand.MAIN_HAND; }
    public HumanoidArm getMainArm() { return HumanoidArm.RIGHT; }
    public double blockInteractionRange() { return 4.5; }
    public boolean isShiftKeyDown() { return false; }
    public ItemStack getMainHandItem() { return held; }
    public ItemStack getItemBySlot(EquipmentSlot slot) { return held; }
  }

  static Probe probe() throws Exception {
    var level = (Probe) unsafe.allocateInstance(Probe.class);
    level.blocks = new HashMap<>(); level.border = new WorldBorder(); level.rng = RandomSource.create(1); level.seen = new JsonObject();
    return level;
  }

  static void facts(Path out) throws Exception {
    var facts = new JsonObject();
    facts.addProperty("version", SharedConstants.getCurrentVersion().id()); facts.addProperty("server_sha1", VersionMetadata.serverSha1());
    var blocks = new JsonObject();
    for (var b : BuiltInRegistries.BLOCK) if (b instanceof BrushableBlock brushable) {
      var o = new JsonObject(); o.addProperty("into", name(brushable.getTurnsInto())); o.addProperty("sound", brushable.getBrushSound().location().toString());
      blocks.add(name(b), o);
    }
    facts.add("blocks", blocks); facts.addProperty("sound", SoundEvents.BRUSH_GENERIC.location().toString());
    facts.addProperty("ticks", Items.BRUSH.getUseDuration(new ItemStack(Items.BRUSH), null));
    Files.writeString(out, new GsonBuilder().setPrettyPrinting().create().toJson(facts) + "\n");
  }

  static JsonArray uses() throws Exception {
    var out = new JsonArray(); var brush = (BrushItem) Items.BRUSH; var stack = new ItemStack(brush);
    for (var block : List.of(Blocks.STONE, Blocks.SUSPICIOUS_SAND, Blocks.SUSPICIOUS_GRAVEL, Blocks.AIR, Blocks.WATER, Blocks.SHORT_GRASS)) {
      var level = probe(); level.blocks.put(AT, block.defaultBlockState());
      var user = (User) unsafe.allocateInstance(User.class); user.held = stack;
      field(Entity.class, "position").set(user, new Vec3(5.5, 71, -8.5)); field(Entity.class, "xRot").setFloat(user, 90.0F); field(Entity.class, "xRotO").setFloat(user, 90.0F); field(Entity.class, "eyeHeight").setFloat(user, 1.62F);
      field(Entity.class, "level").set(user, level); user.setBoundingBox(new AABB(5.2, 71, -8.8, 5.8, 72.8, -8.2));
      var ticks = new JsonArray();
      for (int left = 200; left > 0; left--) {
        level.seen = new JsonObject(); user.released = false;
        brush.onUseTick(level, user, stack, left);
        if (level.seen.size() > 0 || user.released) { level.seen.addProperty("left", left); level.seen.addProperty("released", user.released); ticks.add(level.seen); }
        if (user.released) break;
      }
      var row = new JsonObject(); row.addProperty("block", name(block)); row.add("ticks", ticks); out.add(row);
    }
    return out;
  }

  static JsonArray digs() throws Exception {
    var out = new JsonArray();
    for (int n = 0; n < 300; n++) {
      var r = new Random(3400L + n); var level = probe();
      var block = n % 2 == 0 ? Blocks.SUSPICIOUS_SAND : Blocks.SUSPICIOUS_GRAVEL;
      int start = n % 7 == 0 ? r.nextInt(4) : 0; // Left dusted by another run of the game.
      var state = block.defaultBlockState().setValue(BlockStateProperties.DUSTED, start);
      level.blocks.put(AT, state); level.blocks.put(AT.below(), Blocks.STONE.defaultBlockState());
      level.entity = new BrushableBlockEntity(AT, state); level.entity.setLevel(level);
      int count = n % 5 == 0 ? 0 : n % 5 == 1 ? 64 : 1;
      if (count > 0) field(BrushableBlockEntity.class, "item").set(level.entity, new ItemStack(Items.EMERALD, count));
      level.time = 1000 + r.nextInt(5);
      var row = new JsonObject(); row.addProperty("block", name(block)); row.addProperty("state", Block.getId(state)); row.addProperty("count", count); row.addProperty("start", level.time);
      var steps = new JsonArray(); int every = n % 3 == 0 ? 10 : 1 + r.nextInt(14); int pause = 0; boolean done = false;
      for (int t = 0; t < 400 && !done; t++) {
        level.time++; level.seen = new JsonObject();
        boolean ticked = level.due != null && level.due <= level.time;
        if (ticked) { level.due = null; level.getBlockState(AT).tick(level, AT, level.rng); }
        int face = -1; boolean wears = false;
        if (pause > 0) pause--;
        else if (t % every == 0) {
          face = n % 4 == 0 ? r.nextInt(6) : 1;
          level.rng = RandomSource.create(n * 1000L + t); level.seen.addProperty("split", RandomSource.create(n * 1000L + t).nextInt(21) + 10);
          wears = level.entity.brush(level.time, level, null, Direction.from3DDataValue(face), ItemStack.EMPTY);
          if (n % 3 != 0 && r.nextInt(6) == 0) pause = r.nextInt(90);
        }
        done = !level.getBlockState(AT).is(block);
        var hit = level.entity.getHitDirection();
        var step = new JsonArray(); step.add(face); step.add(wears); step.add(Block.getId(level.getBlockState(AT))); step.add(hit == null ? -1 : hit.get3DDataValue());
        step.add(level.due == null || done ? -1 : level.due); step.add(level.seen); steps.add(step);
      }
      row.add("steps", steps); out.add(row);
    }
    return out;
  }

  public static void main(String[] args) throws Exception {
    SharedConstants.tryDetectVersion(); Bootstrap.bootStrap();
    unsafe = (sun.misc.Unsafe) field(sun.misc.Unsafe.class, "theUnsafe").get(null);
    registries = WorldgenFactsOracle.loadRegistries(List.of());
    if (args[0].equals("facts")) { facts(Path.of(args[1])); return; }
    var cases = new JsonObject(); cases.addProperty("version", SharedConstants.getCurrentVersion().id());
    cases.add("uses", uses()); cases.add("digs", digs());
    Files.writeString(Path.of(args[1]), cases.toString());
  }
}
