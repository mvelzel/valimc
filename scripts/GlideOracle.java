import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.SharedConstants;
import net.minecraft.core.*;
import net.minecraft.core.component.DataComponents;
import net.minecraft.server.Bootstrap;
import net.minecraft.server.level.ServerLevel;
import net.minecraft.sounds.SoundEvent;
import net.minecraft.world.damagesource.*;
import net.minecraft.world.effect.*;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.player.*;
import net.minecraft.world.item.*;
import net.minecraft.world.level.GameType;
import net.minecraft.world.level.material.*;
import net.minecraft.world.phys.Vec3;

/**
 * Gliding with an elytra (VMC-046e): `Player.travel` of a gliding player
 * with nothing in its way (`updateFallFlyingMovement`), the damage and sound
 * of a wall that took speed (`handleFallFlyingCollisions`), and the stacks a
 * slot can glide with (`LivingEntity.canGlideUsing`).
 */
public class GlideOracle {
  static class Level extends ServerLevel {
    private Level() { super(null,null,null,null,null,null, List.of(),false); }
    public FluidState getFluidState(BlockPos p) { return Fluids.EMPTY.defaultFluidState(); }
  }

  static class Glider extends Player {
    Level world; Abilities abilities; float yaw, pitch; double gravity; Vec3 after; double damage; String sound;
    private Glider() { super(null, null); }
    public GameType gameMode() { return GameType.SURVIVAL; }
    public ServerLevel level() { return world; }
    public Abilities getAbilities() { return abilities; }
    public boolean isPassenger() { return false; }
    public boolean isSwimming() { return false; }
    public boolean isSilent() { return false; }
    public boolean isFallFlying() { return true; }
    public boolean isInLiquid() { return false; }
    public boolean onClimbable() { return false; }
    public BlockPos blockPosition() { return BlockPos.ZERO; }
    public float getYRot() { return yaw; }
    public float getXRot() { return pitch; }
    protected double getEffectiveGravity() { return getDeltaMovement().y <= 0.0 ? Math.min(gravity, .08) : .08; }
    // The move leaves the velocity (a clear path) or `after` (a wall's).
    public void move(MoverType type, Vec3 requested) { if (after != null) setDeltaMovement(after); }
    public DamageSources damageSources() { return sources; }
    public boolean hurtServer(ServerLevel level, DamageSource source, float amount) { damage = amount; return true; }
    public void playSound(SoundEvent s, float volume, float pitch) { sound = s.location().toString(); }
  }

  static DamageSources sources;

  static String bits(double d) { return HexFormat.of().toHexDigits(Double.doubleToRawLongBits(d)); }
  static JsonArray bits(Vec3 v) { var a = new JsonArray(); a.add(bits(v.x)); a.add(bits(v.y)); a.add(bits(v.z)); return a; }

  public static void main(String[] args) throws Exception {
    SharedConstants.tryDetectVersion(); Bootstrap.bootStrap();
    net.minecraft.core.registries.BuiltInRegistries.DATA_COMPONENT_INITIALIZERS.build(net.minecraft.data.registries.VanillaRegistries.createWorldLookup()).forEach(c -> c.apply());
    var f = sun.misc.Unsafe.class.getDeclaredField("theUnsafe"); f.setAccessible(true); var unsafe = (sun.misc.Unsafe)f.get(null);
    sources = (DamageSources)unsafe.allocateInstance(DamageSources.class);
    var p = (Glider)unsafe.allocateInstance(Glider.class);
    p.world = (Level)unsafe.allocateInstance(Level.class); p.abilities = new Abilities();
    // `Entity.hurt` reads the field.
    var level = Entity.class.getDeclaredField("level"); level.setAccessible(true); level.set(p, p.world);

    var glides = new JsonArray();
    var speeds = List.of(Vec3.ZERO, new Vec3(.2, -1, -.3), new Vec3(-.7, .4, 1.1), new Vec3(0, -.05, 0), new Vec3(1.6, -.2, .1), new Vec3(-2.5, -3.2, 1.9));
    for (var speed : speeds)
      for (float pitch : new float[]{-90, -60, -33.3f, -5, 0, 1.5f, 12.345f, 45, 89.9f, 90})
        for (float yaw : new float[]{0, 12.345f, 90, -90, 179.99f, -135.5f})
          for (double gravity : new double[]{.08, .01}) {
            p.pitch = pitch; p.yaw = yaw; p.gravity = gravity; p.after = null; p.horizontalCollision = false;
            p.setDeltaMovement(speed); p.travel(Vec3.ZERO);
            var c = new JsonObject(); c.add("initial", bits(speed)); c.addProperty("pitch", bits(pitch)); c.addProperty("yaw", bits(yaw));
            c.addProperty("slow", gravity < .08); c.add("velocity", bits(p.getDeltaMovement())); glides.add(c);
          }

    // Walls: the speed before and after the move, and what it did.
    var walls = new JsonArray();
    for (double before : new double[]{.2, .3, .31, .5, .69, .7, .71, 1.0, 1.5, 2.4, 3.3})
      for (double kept : new double[]{0, .1, .35})
        for (boolean collided : new boolean[]{false, true}) {
          var speed = new Vec3(before * .6, -.1, before * .8);
          p.pitch = 0; p.yaw = 0; p.gravity = .08; p.horizontalCollision = collided; p.after = new Vec3(0, -.1, kept);
          p.damage = 0; p.sound = null;
          p.setDeltaMovement(speed); p.travel(Vec3.ZERO);
          var c = new JsonObject(); c.add("before", bits(speed)); c.add("after", bits(p.after)); c.addProperty("collided", collided);
          c.addProperty("damage", bits(p.damage)); c.addProperty("sound", p.sound); walls.add(c);
        }

    // Which stacks glide, in which slots.
    var gliders = new JsonArray();
    var stacks = new ArrayList<ItemStack>();
    for (int damage : new int[]{0, 1, 430, 431, 432}) { var s = new ItemStack(Items.ELYTRA); s.setDamageValue(damage); stacks.add(s); }
    var unbreakable = new ItemStack(Items.ELYTRA); unbreakable.setDamageValue(431);
    unbreakable.set(DataComponents.UNBREAKABLE, net.minecraft.util.Unit.INSTANCE); stacks.add(unbreakable);
    var plain = new ItemStack(Items.ELYTRA); plain.remove(DataComponents.GLIDER); stacks.add(plain);
    var bare = new ItemStack(Items.ELYTRA); bare.remove(DataComponents.EQUIPPABLE); stacks.add(bare);
    var helmet = new ItemStack(Items.IRON_HELMET); helmet.set(DataComponents.GLIDER, net.minecraft.util.Unit.INSTANCE); stacks.add(helmet);
    stacks.add(new ItemStack(Items.IRON_CHESTPLATE));
    var stone = new ItemStack(Items.STONE); stone.set(DataComponents.GLIDER, net.minecraft.util.Unit.INSTANCE); stacks.add(stone);
    for (var stack : stacks) {
      var c = new JsonObject();
      c.addProperty("item", BuiltIn.id(stack)); c.addProperty("damage", stack.getDamageValue());
      c.addProperty("glider", stack.has(DataComponents.GLIDER)); c.addProperty("equippable", stack.has(DataComponents.EQUIPPABLE));
      c.addProperty("unbreakable", stack.has(DataComponents.UNBREAKABLE));
      var slots = new JsonArray();
      for (var slot : EquipmentSlot.VALUES) if (LivingEntity.canGlideUsing(stack, slot)) slots.add(slot.getName());
      c.add("slots", slots); gliders.add(c);
    }

    var result = new JsonObject(); result.add("glides", glides); result.add("walls", walls); result.add("gliders", gliders);
    Files.writeString(Path.of(args[0]), new Gson().toJson(result));
    System.out.println("PASS: " + glides.size() + " glides, " + walls.size() + " walls and " + gliders.size() + " stacks.");
  }

  static class BuiltIn {
    static String id(ItemStack s) { return net.minecraft.core.registries.BuiltInRegistries.ITEM.getKey(s.getItem()).toString(); }
  }
}
