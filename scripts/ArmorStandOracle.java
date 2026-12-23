import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.*;
import net.minecraft.core.component.*;
import net.minecraft.core.registries.*;
import net.minecraft.nbt.*;
import net.minecraft.network.chat.Component;
import net.minecraft.network.protocol.game.*;
import net.minecraft.util.Mth;
import net.minecraft.world.InteractionHand;
import net.minecraft.world.damagesource.*;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.decoration.ArmorStand;
import net.minecraft.world.item.*;
import net.minecraft.world.item.enchantment.*;
import net.minecraft.world.level.gamerules.GameRules;
import net.minecraft.world.phys.*;

/**
 * Armour stands (VMC-051c2), `cases OUT`: entity data loaded and saved with
 * the packets a client gets and its boxes (`saves`), runs of hits (`hits`),
 * what a click with or without an item swaps (`uses`) and the way a placed
 * one faces (`turns`).
 */
public class ArmorStandOracle {
  static HangingOracle.Wall level;

  /** Without its loot table, which vanilla has none of. */
  static class Stand extends ArmorStand {
    Stand() { super(EntityTypes.ARMOR_STAND, HangingOracle.level); }
    void settled() { firstTick = false; }
    protected void dropAllDeathLoot(net.minecraft.server.level.ServerLevel level, DamageSource source) { }
  }

  static Stand stand(CompoundTag tag) {
    var s = new Stand(); s.setId(300); HangingOracle.load(s, tag); s.setUUID(new UUID(3, 4)); return s;
  }

  static ItemStack item(Item item, int count, boolean named) {
    var s = new ItemStack(item, count); if (named) s.set(DataComponents.CUSTOM_NAME, Component.literal("Mine")); return s;
  }
  static ItemStack cursed(Item item) {
    var s = new ItemStack(item);
    s.enchant(HangingOracle.registries.lookupOrThrow(Registries.ENCHANTMENT).getOrThrow(Enchantments.VANISHING_CURSE), 1); return s;
  }

  static JsonObject worn(ArmorStand s) {
    var o = new JsonObject();
    for (var slot : EquipmentSlot.VALUES) if (s.hasItemInSlot(slot)) o.addProperty(slot.getName(), HangingOracle.hex(s.getItemBySlot(slot)));
    return o;
  }

  static CompoundTag flags(int bits, int locked) {
    var tag = SpawnEggOracle.compound("Small", (bits & 1) != 0, "ShowArms", (bits & 2) != 0, "NoBasePlate", (bits & 4) != 0,
        "Marker", (bits & 8) != 0, "Invisible", (bits & 16) != 0, "Invulnerable", (bits & 32) != 0, "NoGravity", (bits & 64) != 0);
    tag.putInt("DisabledSlots", locked);
    tag.put("Pos", SpawnEggOracle.list(DoubleTag.valueOf(5.25), DoubleTag.valueOf(70.5), DoubleTag.valueOf(-8.75)));
    return tag;
  }

  static ListTag turn(float x, float y, float z) { return SpawnEggOracle.list(FloatTag.valueOf(x), FloatTag.valueOf(y), FloatTag.valueOf(z)); }

  static JsonArray saves() {
    var out = new JsonArray(); var tags = new ArrayList<CompoundTag>();
    for (int bits = 0; bits < 128; bits++) tags.add(flags(bits, bits * 7919 % 4194304));
    var posed = flags(2, 0);
    posed.put("Pose", SpawnEggOracle.compound("Head", turn(10, 20, 30), "Body", turn(-5, 400, .25f), "LeftArm", turn(0, 0, 0), "RightArm", turn(-90, 12, 1),
        "LeftLeg", turn(33, -3, 3), "RightLeg", turn(-1, 0, -1)));
    posed.put("Rotation", SpawnEggOracle.list(FloatTag.valueOf(135), FloatTag.valueOf(0)));
    posed.putString("CustomName", "Posed"); posed.putFloat("Health", 7.5f); tags.add(posed);
    var part = flags(0, 0); part.put("Pose", SpawnEggOracle.compound("RightArm", turn(1, 2, 3))); tags.add(part);
    for (var tag : tags) {
      var s = stand(tag); var o = new JsonObject();
      o.addProperty("data", HangingOracle.hex(tag)); o.addProperty("save", HangingOracle.hex(HangingOracle.saved(s)));
      var values = s.getEntityData().getNonDefaultValues(); var meta = HangingOracle.buffer();
      ClientboundSetEntityDataPacket.STREAM_CODEC.encode(meta, new ClientboundSetEntityDataPacket(300, values == null ? List.of() : values));
      o.addProperty("metadata", HangingOracle.hex(meta)); o.add("box", HangingOracle.box(s.getBoundingBox())); o.addProperty("eye", s.getEyeHeight());
      out.add(o);
    }
    return out;
  }

  static JsonArray hits() throws Exception {
    var out = new JsonArray(); var s = level.sources;
    var survivor = new BucketMobOracle.BucketPlayer(false); var creative = new BucketMobOracle.BucketPlayer(true); var guest = new BucketMobOracle.BucketPlayer(false);
    survivor.getAbilities().mayBuild = true; creative.getAbilities().mayBuild = true; guest.getAbilities().mayBuild = false;
    var zombie = MobAiOracle.mob("minecraft:zombie", level);
    var arrow = new net.minecraft.world.entity.projectile.arrow.Arrow(EntityTypes.ARROW, level);
    var sources = new LinkedHashMap<String, DamageSource>();
    sources.put("survivor", s.playerAttack(survivor)); sources.put("creative", s.playerAttack(creative)); sources.put("guest", s.playerAttack(guest));
    sources.put("mob", s.mobAttack(zombie)); sources.put("explosion", s.explosion(null, null)); sources.put("player_explosion", s.explosion(null, survivor));
    sources.put("in_fire", s.inFire()); sources.put("on_fire", s.onFire()); sources.put("lava", s.lava()); sources.put("fall", s.fall()); sources.put("cactus", s.cactus());
    sources.put("arrow", s.arrow(arrow, survivor)); sources.put("mob_arrow", s.arrow(arrow, zombie)); sources.put("creative_arrow", s.arrow(arrow, creative));
    sources.put("void", s.fellOutOfWorld()); sources.put("kill", s.genericKill());
    var names = List.copyOf(sources.keySet());
    var runs = new ArrayList<List<String>>();
    for (var name : names) { runs.add(List.of(name, name, name)); runs.add(List.of("survivor", name)); runs.add(List.of("in_fire", name, name)); }
    runs.add(Collections.nCopies(8, "on_fire")); runs.add(List.of("on_fire", "on_fire", "on_fire", "on_fire", "in_fire", "in_fire", "on_fire"));
    for (var run : runs) for (int bits : new int[]{0, 1, 8, 16, 32}) for (int gap : new int[]{1, 5, 6}) for (boolean griefing : new boolean[]{true, false}) {
      level.rules.set(GameRules.MOB_GRIEFING, griefing, null); level.log = null; level.time = 1000;
      var e = stand(flags(bits, 0)); e.setCustomName(bits == 1 ? Component.literal("Mine") : null);
      e.setItemSlot(EquipmentSlot.HEAD, item(Items.IRON_HELMET, 1, true)); e.setItemSlot(EquipmentSlot.FEET, cursed(Items.GOLDEN_BOOTS));
      e.setItemSlot(EquipmentSlot.OFFHAND, item(Items.SHIELD, 1, false));
      var o = new JsonObject(); o.addProperty("bits", bits); o.addProperty("gap", gap); o.addProperty("griefing", griefing); var steps = new JsonArray();
      for (var name : run) {
        if (e.isRemoved()) break;
        level.time += gap; level.log = new JsonArray();
        var step = new JsonObject(); step.addProperty("source", name); step.addProperty("hurt", e.hurtServer(level, sources.get(name), 1f));
        step.addProperty("removed", e.isRemoved()); step.addProperty("health", e.getHealth()); step.addProperty("fire", e.getRemainingFireTicks());
        step.add("log", level.log); steps.add(step);
      }
      o.add("steps", steps); out.add(o);
    }
    level.rules.set(GameRules.MOB_GRIEFING, true, null); level.log = null; return out;
  }

  static JsonArray uses() {
    var out = new JsonArray(); var pick = new Random(77);
    var held = List.of(ItemStack.EMPTY, item(Items.IRON_HELMET, 1, false), item(Items.CARVED_PUMPKIN, 3, false), item(Items.ELYTRA, 1, false),
        item(Items.GOLDEN_LEGGINGS, 1, true), item(Items.LEATHER_BOOTS, 1, false), item(Items.STICK, 5, false), item(Items.DIAMOND_SWORD, 1, true),
        item(Items.SHIELD, 1, false), item(Items.WOLF_ARMOR, 1, false), item(Items.SADDLE, 1, false));
    var armour = Map.of(EquipmentSlot.HEAD, Items.CHAINMAIL_HELMET, EquipmentSlot.CHEST, Items.IRON_CHESTPLATE, EquipmentSlot.LEGS, Items.IRON_LEGGINGS,
        EquipmentSlot.FEET, Items.IRON_BOOTS, EquipmentSlot.MAINHAND, Items.APPLE, EquipmentSlot.OFFHAND, Items.TORCH);
    var heights = new double[]{0, .05, .1, .3, .45, .5, .54, .6, .8, .9, .95, 1.1, 1.2, 1.3, 1.59, 1.6, 1.9};
    for (int n = 0; n < 6000; n++) {
      var stack = pick.nextInt(3) == 0 ? ItemStack.EMPTY : held.get(pick.nextInt(held.size()));
      int bits = pick.nextInt(4) | (pick.nextInt(20) == 0 ? 8 : 0);
      int locked = pick.nextInt(3) > 0 ? 0 : pick.nextInt(1 << 22) & pick.nextInt(1 << 22);
      level.log = null; var e = stand(flags(bits, locked)); int full = pick.nextInt(3);
      for (var slot : EquipmentSlot.VALUES) if (armour.containsKey(slot) && pick.nextInt(3) < full) e.setItemSlot(slot, new ItemStack(armour.get(slot)));
      boolean creative = pick.nextInt(3) == 0; var player = new BucketMobOracle.BucketPlayer(creative);
      player.setItemInHand(InteractionHand.MAIN_HAND, stack.copy());
      double y = heights[pick.nextInt(heights.length)] * ((bits & 1) != 0 ? .5 : 1);
      var o = new JsonObject(); o.addProperty("bits", bits); o.addProperty("locked", locked); o.add("before", worn(e)); o.addProperty("held", HangingOracle.hex(stack));
      o.addProperty("creative", creative); o.addProperty("height", MobAiOracle.bits(y));
      level.log = new JsonArray(); e.settled();
      var result = e.interact(player, InteractionHand.MAIN_HAND, new Vec3(0, y, 0));
      o.addProperty("used", result.consumesAction()); o.add("after", worn(e)); o.addProperty("hand", HangingOracle.hex(player.getItemInHand(InteractionHand.MAIN_HAND)));
      o.add("log", level.log); out.add(o);
    }
    level.log = null; return out;
  }

  static JsonArray turns() {
    var out = new JsonArray();
    for (float yaw = -400; yaw <= 400; yaw += 11.25f) {
      var a = new JsonArray(); a.add(yaw); a.add(Mth.floor((Mth.wrapDegrees(yaw - 180.0F) + 22.5F) / 45.0F) * 45.0F); out.add(a);
    }
    return out;
  }

  public static void main(String[] args) throws Exception {
    HangingOracle.boot(); level = HangingOracle.level;
    var out = new JsonObject();
    out.add("saves", saves()); out.add("hits", hits()); out.add("uses", uses()); out.add("turns", turns());
    Files.writeString(Path.of(args[1]), new GsonBuilder().disableHtmlEscaping().serializeNulls().create().toJson(out) + "\n");
    System.out.println("PASS: " + args[0]);
  }
}
