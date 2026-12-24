import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.*;
import net.minecraft.core.component.DataComponents;
import net.minecraft.core.particles.*;
import net.minecraft.core.registries.*;
import net.minecraft.nbt.*;
import net.minecraft.network.chat.Component;
import net.minecraft.network.protocol.game.*;
import net.minecraft.world.InteractionHand;
import net.minecraft.world.damagesource.DamageSource;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.decoration.*;
import net.minecraft.world.entity.item.ItemEntity;
import net.minecraft.world.item.*;
import net.minecraft.world.item.context.UseOnContext;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.gamerules.GameRules;
import net.minecraft.world.phys.*;

/**
 * Cushions (VMC-034r), `cases OUT`: where a click on the top of every block
 * state lays one (`clicks`), what a varied floor, fire and lava do to one that
 * lies somewhere on it (`grounds`), entity data loaded and saved with the
 * packets a client gets (`saves`), what hits and lightning do (`hits`), the
 * item of every colour (`items`) and sitting down and getting up (`sits`).
 */
public class CushionOracle {
  static Floor level;

  static class Floor extends HangingOracle.Wall {
    List<Entity> added = new ArrayList<>();
    public boolean addFreshEntity(Entity e) { super.addFreshEntity(e); added.add(e); return true; }
    public <T extends ParticleOptions> int sendParticles(T o, double x, double y, double z, int n, double a, double b, double c, double s) {
      if (log != null) {
        var j = new JsonObject(); j.addProperty("particles", BuiltInRegistries.PARTICLE_TYPE.getKey(o.getType()).toString());
        j.addProperty("state", Block.getId(((BlockParticleOption)o).getState())); j.add("at", MobAiOracle.bits(new Vec3(x, y, z)));
        j.add("spread", MobAiOracle.bits(new Vec3(a, b, c))); j.addProperty("speed", s); j.addProperty("count", n); log.add(j);
      }
      return 1;
    }
  }

  static JsonArray cell(BlockPos p, BlockState s) {
    var a = new JsonArray(); a.add(p.getX()); a.add(p.getY()); a.add(p.getZ()); a.add(Block.getId(s)); return a;
  }
  static void put(JsonArray cells, BlockPos p, BlockState s) { level.blocks.put(p.immutable(), s); cells.add(cell(p, s)); }

  static BucketMobOracle.BucketPlayer player(boolean creative, Vec3 at, float yaw) {
    var p = new BucketMobOracle.BucketPlayer(creative); p.setPos(at.x, at.y, at.z); p.setYRot(yaw); return p;
  }

  // What stands beside, over and in what is clicked.
  static List<BlockState> odd() { return List.of(Blocks.STONE.defaultBlockState(), Blocks.OAK_SLAB.defaultBlockState(), Blocks.GLASS.defaultBlockState(),
      Blocks.CARPET.pick(DyeColor.RED).defaultBlockState(), Blocks.TORCH.defaultBlockState(), Blocks.WATER.defaultBlockState(), Blocks.OAK_FENCE.defaultBlockState(),
      Blocks.OAK_STAIRS.defaultBlockState(), Blocks.FIRE.defaultBlockState(), Blocks.LAVA.defaultBlockState(), Blocks.SHORT_GRASS.defaultBlockState(),
      Blocks.OAK_TRAPDOOR.defaultBlockState(), Blocks.CAULDRON.defaultBlockState(), Blocks.SOUL_FIRE.defaultBlockState(), Blocks.OAK_LEAVES.defaultBlockState(),
      Blocks.IRON_BARS.defaultBlockState(), Blocks.SNOW.defaultBlockState(), Blocks.BAMBOO.defaultBlockState(), Blocks.SCAFFOLDING.defaultBlockState(),
      Blocks.POWDER_SNOW.defaultBlockState(), Blocks.HOPPER.defaultBlockState(), Blocks.OAK_SLAB.defaultBlockState().setValue(SlabBlock.TYPE, net.minecraft.world.level.block.state.properties.SlabType.TOP)); }

  static JsonArray clicks() {
    var out = new JsonArray(); var pick = new Random(34); var odd = odd(); var at = new BlockPos(8, 70, 8);
    for (var state : Block.BLOCK_STATE_REGISTRY) {
      // Pistons on the move and shulker boxes are as their block entities say.
      if (state.is(Blocks.MOVING_PISTON)) continue;
      boolean hollow = state.is(net.minecraft.tags.BlockTags.CUSHION_USES_COLLISION_SHAPE);
      for (int n = hollow ? 12 : 1; n > 0; n--) {
        level.blocks.clear(); level.entities.clear(); level.added.clear(); var cells = new JsonArray();
        put(cells, at, state);
        if (pick.nextInt(4) == 0) put(cells, at.above(), odd.get(pick.nextInt(odd.size())));
        put(cells, at.below(), pick.nextInt(6) == 0 ? odd.get(pick.nextInt(odd.size())) : Blocks.STONE.defaultBlockState());
        var shape = state.getShape(level, at);
        double x = pick.nextDouble(), z = pick.nextDouble(), y = shape.isEmpty() ? pick.nextDouble() : Math.min(1, shape.bounds().maxY);
        if (hollow && pick.nextInt(3) > 0) y = pick.nextInt(9) / 8.0;
        var face = pick.nextInt(12) == 0 ? Direction.values()[pick.nextInt(6)] : Direction.UP;
        var click = new Vec3(8 + x, 70 + y, 8 + z);
        float yaw = pick.nextFloat() * 720 - 360;
        var who = player(false, new Vec3(8 + pick.nextDouble() * 4 - 1.5, 69 + pick.nextDouble() * 3, 8 + pick.nextDouble() * 4 - 1.5), yaw);
        var stack = new ItemStack(Items.CUSHION.pick(DyeColor.values()[pick.nextInt(16)]), 2);
        who.setItemInHand(InteractionHand.MAIN_HAND, stack);
        if (pick.nextInt(12) == 0) { var other = new Cushion(EntityTypes.CUSHION, level); other.setPos(8.5 + pick.nextDouble(), 70 + pick.nextDouble() * 1.2, 8.5); level.entities.add(other); }
        level.log = new JsonArray();
        var eye = who.getEyePosition();
        var result = stack.getItem().useOn(new UseOnContext(who, InteractionHand.MAIN_HAND, new BlockHitResult(click, face, at, false)));
        var o = new JsonObject(); o.add("cells", cells); o.addProperty("face", face.get3DDataValue());
        o.add("cursor", MobAiOracle.bits(new Vec3(click.x - 8, click.y - 70, click.z - 8))); o.add("eye", MobAiOracle.bits(eye)); o.addProperty("yaw", Float.floatToRawIntBits(yaw));
        if (!level.entities.isEmpty()) o.add("other", MobAiOracle.bits(level.entities.get(0).position()));
        if (result.consumesAction() != (stack.getCount() == 1)) throw new IllegalStateException("not used up");
        var laid = level.added.stream().filter(e -> e instanceof Cushion).findFirst();
        if (laid.isPresent()) {
          var e = laid.get(); o.add("position", MobAiOracle.bits(e.position())); o.addProperty("turned", e.getYRot()); o.addProperty("removed", e.isRemoved());
          o.addProperty("colour", ((Cushion)e).getColor().getName()); o.addProperty("item", HangingOracle.hex(stack)); o.add("log", level.log);
        }
        out.add(o);
      }
    }
    level.blocks.clear(); level.entities.clear(); level.log = null; return out;
  }

  static JsonArray grounds() throws Exception {
    var out = new JsonArray(); var pick = new Random(35); var odd = odd();
    var turn = MobAiOracle.field(BlockAttachedEntity.class, "ticksSinceLastCheck");
    for (int n = 0; n < 6000; n++) {
      level.blocks.clear(); level.entities.clear(); var cells = new JsonArray(); int rare = 1 + pick.nextInt(6);
      for (int x = -1; x <= 1; x++) for (int z = -1; z <= 1; z++) for (int y = -2; y <= 2; y++) {
        var base = y < 0 ? Blocks.STONE.defaultBlockState() : Blocks.AIR.defaultBlockState();
        put(cells, new BlockPos(-6 + x, 40 + y, 3 + z), pick.nextInt(rare) == 0 ? (pick.nextInt(3) == 0 ? base : odd.get(pick.nextInt(odd.size()))) : base);
      }
      double height = switch (pick.nextInt(6)) { case 0 -> .5; case 1 -> .0625; case 2 -> pick.nextInt(17) / 16.0; case 3 -> pick.nextInt(65) / 64.0; case 4 -> pick.nextDouble(); default -> 0; };
      var at = pick.nextInt(3) == 0 ? new Vec3(-6 + pick.nextInt(17) / 16.0, 40 + height, 3 + pick.nextDouble()) : new Vec3(-5.5, 40 + height, 3.5);
      var e = new Cushion(EntityTypes.CUSHION, level); e.setPos(at.x, at.y, at.z); e.setColor(DyeColor.BLUE);
      boolean invulnerable = pick.nextInt(5) == 0; if (invulnerable) { var tag = HangingOracle.saved(e); tag.putBoolean("Invulnerable", true); HangingOracle.load(e, tag); }
      var o = new JsonObject(); o.add("cells", cells); o.add("at", MobAiOracle.bits(at)); o.addProperty("invulnerable", invulnerable);
      o.addProperty("fits", Cushion.canBePlacedAt(level, e.getBoundingBox())); o.addProperty("lies", e.survives());
      level.log = new JsonArray(); turn.setInt(e, 100); e.tick();
      o.addProperty("removed", e.isRemoved()); o.addProperty("killed", e.getRemovalReason() == Entity.RemovalReason.KILLED); o.add("log", level.log); out.add(o);
    }
    level.blocks.clear(); level.log = null; return out;
  }

  static JsonArray saves() {
    var out = new JsonArray(); var pos = SpawnEggOracle.list(DoubleTag.valueOf(5.5), DoubleTag.valueOf(70.0625), DoubleTag.valueOf(-8.25));
    var turned = SpawnEggOracle.list(FloatTag.valueOf(270), FloatTag.valueOf(0)); var data = new ArrayList<CompoundTag>();
    data.add(SpawnEggOracle.compound("Pos", pos)); data.add(SpawnEggOracle.compound("Pos", pos, "color", "mauve", "Rotation", turned));
    data.add(SpawnEggOracle.compound("Pos", pos, "block_pos", SpawnEggOracle.ints(40, 70, 0), "color", "red", "CustomName", "Named", "Invulnerable", true));
    for (var c : DyeColor.values()) data.add(SpawnEggOracle.compound("Pos", pos, "block_pos", SpawnEggOracle.ints(5, 69, -9), "color", c.getName(), "Rotation", turned));
    for (var tag : data) {
      var e = new Cushion(EntityTypes.CUSHION, level); e.setId(300); HangingOracle.load(e, tag); e.setUUID(new UUID(3, 4));
      var o = new JsonObject(); o.addProperty("data", HangingOracle.hex(tag)); o.addProperty("save", HangingOracle.hex(HangingOracle.saved(e)));
      var values = e.getEntityData().getNonDefaultValues(); var meta = HangingOracle.buffer();
      if (values != null) { ClientboundSetEntityDataPacket.STREAM_CODEC.encode(meta, new ClientboundSetEntityDataPacket(300, values)); }
      o.addProperty("metadata", HangingOracle.hex(meta));
      var spawn = HangingOracle.buffer(); ClientboundAddEntityPacket.STREAM_CODEC.encode(spawn, new ClientboundAddEntityPacket(300, e.getUUID(), e.getX(), e.getY(), e.getZ(), e.getXRot(), e.getYRot(), e.getType(), 0, Vec3.ZERO, e.getYHeadRot()));
      o.addProperty("spawn", HangingOracle.hex(spawn));
      o.add("box", HangingOracle.box(e.getBoundingBox())); o.add("position", MobAiOracle.bits(e.position())); o.addProperty("pick", HangingOracle.hex(e.getPickResult())); out.add(o);
    }
    return out;
  }

  static Cushion subject(DyeColor colour, boolean invulnerable, boolean named) {
    var e = new Cushion(EntityTypes.CUSHION, level); e.setPos(5.5, 70.5, -8.5); e.setColor(colour);
    var tag = HangingOracle.saved(e); tag.putBoolean("Invulnerable", invulnerable); HangingOracle.load(e, tag);
    if (named) e.setCustomName(Component.literal("Mine"));
    return e;
  }

  static JsonArray hits() throws Exception {
    var out = new JsonArray(); var s = level.sources;
    var survivor = player(false, Vec3.ZERO, 0); var creative = player(true, Vec3.ZERO, 0); var visitor = player(false, Vec3.ZERO, 0);
    survivor.getAbilities().mayBuild = true; creative.getAbilities().mayBuild = true; visitor.getAbilities().mayBuild = false;
    var zombie = MobAiOracle.mob("minecraft:zombie", level); var sources = new LinkedHashMap<String, DamageSource>();
    sources.put("survivor", s.playerAttack(survivor)); sources.put("creative", s.playerAttack(creative)); sources.put("visitor", s.playerAttack(visitor));
    sources.put("mob", s.mobAttack(zombie)); sources.put("explosion", s.explosion(null, null)); sources.put("fire", s.inFire()); sources.put("lava", s.lava());
    sources.put("visitor_thrown", s.thrown(null, visitor)); sources.put("mob_thrown", s.thrown(null, zombie)); sources.put("void", s.fellOutOfWorld());
    sources.put("fall", s.fall()); sources.put("lightning", s.lightningBolt());
    for (int flags = 0; flags < 4; flags++) for (var source : sources.entrySet()) for (int rules = 0; rules < 4; rules++) {
      level.rules.set(GameRules.MOB_GRIEFING, (rules & 1) == 0, null); level.rules.set(GameRules.ENTITY_DROPS, (rules & 2) == 0, null);
      level.log = null; level.added.clear(); var e = subject(DyeColor.values()[(flags * 5 + rules) % 16], (flags & 1) != 0, (flags & 2) != 0); level.log = new JsonArray();
      var o = new JsonObject(); o.addProperty("colour", e.getColor().getName()); o.addProperty("flags", flags); o.addProperty("source", source.getKey()); o.addProperty("rules", rules);
      if (source.getKey().equals("lightning")) {
        e.thunderHit(level, new LightningBolt(EntityTypes.LIGHTNING_BOLT, level)); o.addProperty("hurt", e.isRemoved());
        for (var a : level.added) o.addProperty("spared", ((ItemEntity)a).getInvulnerableTime());
      } else o.addProperty("hurt", e.hurtServer(level, source.getValue(), 3f));
      o.addProperty("removed", e.isRemoved()); o.add("log", level.log); out.add(o);
    }
    level.rules.set(GameRules.MOB_GRIEFING, true, null); level.rules.set(GameRules.ENTITY_DROPS, true, null); level.log = null; return out;
  }

  static JsonArray items() {
    var out = new JsonArray();
    for (var c : DyeColor.values()) for (int n = 0; n < 2; n++) {
      level.blocks.clear(); level.entities.clear(); level.added.clear(); level.blocks.put(new BlockPos(5, 69, -9), Blocks.STONE.defaultBlockState());
      var stack = new ItemStack(Items.CUSHION.pick(c)); if (n == 1) { stack.set(DataComponents.CUSTOM_NAME, Component.literal("Soft")); stack.set(DataComponents.CUSHION_COLOR, DyeColor.values()[(c.getId() + 3) % 16]); }
      var who = player(true, new Vec3(5, 70, -9), 91); who.setItemInHand(InteractionHand.MAIN_HAND, stack);
      stack.getItem().useOn(new UseOnContext(who, InteractionHand.MAIN_HAND, new BlockHitResult(new Vec3(5.3, 70, -8.6), Direction.UP, new BlockPos(5, 69, -9), false)));
      var e = level.added.get(0); var o = new JsonObject(); o.addProperty("item", HangingOracle.hex(stack)); o.addProperty("save", HangingOracle.hex(HangingOracle.saved(e))); out.add(o);
    }
    level.blocks.clear(); return out;
  }

  static JsonArray sits() {
    var out = new JsonArray(); var pick = new Random(36);
    for (int n = 0; n < 60; n++) {
      level.log = null; var e = subject(DyeColor.LIME, false, false); double y = 70 + pick.nextInt(17) / 16.0; e.setPos(5 + pick.nextDouble(), y, -9 + pick.nextDouble());
      e.setYRot(90 * pick.nextInt(4)); var who = player(false, new Vec3(6, 70, -8), pick.nextFloat() * 360); who.setShiftKeyDown(n % 5 == 4);
      level.log = new JsonArray(); var o = new JsonObject(); o.add("at", MobAiOracle.bits(e.position())); o.addProperty("yaw", e.getYRot()); o.addProperty("sneaks", n % 5 == 4);
      var result = e.interact(who, InteractionHand.MAIN_HAND, Vec3.ZERO); o.addProperty("sits", who.getVehicle() == e); o.addProperty("swings", result instanceof net.minecraft.world.InteractionResult.Success);
      if (who.getVehicle() == e) {
        e.positionRider(who); o.add("seat", MobAiOracle.bits(who.position()));
        var second = player(false, new Vec3(6, 70, -8), 0); o.addProperty("full", !e.interact(second, InteractionHand.MAIN_HAND, Vec3.ZERO).consumesAction());
        who.stopRiding(); o.add("off", MobAiOracle.bits(who.position()));
      }
      o.add("log", level.log); out.add(o);
    }
    level.log = null; return out;
  }

  public static void main(String[] args) throws Exception {
    HangingOracle.wall = Floor.class; HangingOracle.boot(); level = (Floor)HangingOracle.level; level.added = new ArrayList<>();
    var out = new JsonObject();
    out.add("clicks", clicks()); out.add("grounds", grounds()); out.add("saves", saves()); out.add("hits", hits()); out.add("items", items()); out.add("sits", sits());
    Files.writeString(Path.of(args[1]), new GsonBuilder().disableHtmlEscaping().serializeNulls().create().toJson(out) + "\n");
    System.out.println("PASS: " + args[0]);
  }
}
