import com.google.gson.*;
import com.mojang.authlib.GameProfile;
import com.mojang.authlib.properties.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.nbt.*;
import net.minecraft.network.protocol.game.*;
import net.minecraft.world.damagesource.*;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.ai.attributes.Attributes;
import net.minecraft.world.entity.decoration.Mannequin;
import net.minecraft.world.item.*;
import net.minecraft.world.phys.*;

/**
 * Mannequins (VMC-053r6), `cases OUT`: entity data loaded and saved, with the packets a
 * client gets, the box and the eyes, for every pose, size and way to write a profile
 * (`saves`), and runs of hits until they die (`hits`).
 */
public class MannequinOracle {
  static HangingOracle.Wall level;

  /** Without its loot, whose table gives nothing. */
  static class Doll extends Mannequin {
    Doll() { super(EntityTypes.MANNEQUIN, HangingOracle.level); }
    protected void dropAllDeathLoot(net.minecraft.server.level.ServerLevel level, DamageSource source) { dropEquipment(level); }
  }

  static Doll doll(CompoundTag tag) {
    var d = new Doll(); d.setId(300); HangingOracle.load(d, tag); d.setUUID(new UUID(3, 4)); return d;
  }

  static ListTag strings(String... names) {
    var out = new ListTag(); for (var n : names) out.add(StringTag.valueOf(n)); return out;
  }
  static CompoundTag property(String name, String value, String signature) {
    var p = SpawnEggOracle.compound("name", name, "value", value); if (signature != null) p.putString("signature", signature); return p;
  }

  static CompoundTag placed(Object... pairs) {
    var tag = new CompoundTag();
    for (int i = 0; i < pairs.length; i += 2) tag.put((String)pairs[i], tag(pairs[i + 1]));
    tag.put("Pos", SpawnEggOracle.list(DoubleTag.valueOf(5.25), DoubleTag.valueOf(70.5), DoubleTag.valueOf(-8.75)));
    return tag;
  }
  static Tag tag(Object v) {
    return v instanceof Tag t ? t : v instanceof Boolean b ? ByteTag.valueOf(b) : v instanceof Double d ? DoubleTag.valueOf(d) : StringTag.valueOf((String)v);
  }
  static ListTag scale(double base) { return SpawnEggOracle.list(SpawnEggOracle.compound("id", "minecraft:scale", "base", DoubleTag.valueOf(base))); }

  static JsonArray saves() {
    var out = new JsonArray(); var tags = new ArrayList<CompoundTag>();
    var id = new IntArrayTag(new int[]{1, -2, 3, 4});
    var skin = SpawnEggOracle.list(property("textures", "c2tpbg==", "c2ln"), property("other", "x", null));
    var profiles = new ArrayList<Tag>(List.of(StringTag.valueOf("Steve"), StringTag.valueOf("not a name"), new CompoundTag(),
        SpawnEggOracle.compound("name", "Alex"), SpawnEggOracle.compound("id", id), SpawnEggOracle.compound("id", id, "name", "Alex"),
        SpawnEggOracle.compound("id", id, "name", "Alex", "properties", skin), SpawnEggOracle.compound("name", "Alex", "properties", skin),
        SpawnEggOracle.compound("properties", SpawnEggOracle.compound("textures", strings("a", "b"))),
        SpawnEggOracle.compound("texture", "minecraft:entity/player/slim/ari", "model", "slim"),
        SpawnEggOracle.compound("name", "Alex", "cape", "a:b", "elytra", "a:c", "model", "wide")));
    for (var p : profiles) tags.add(placed("profile", p));
    for (var pose : List.of("standing", "crouching", "swimming", "fall_flying", "sleeping", "dying", "sitting", "nothing"))
      for (double size : new double[]{1, .0625, .3, 2.5, 16, 100}) tags.add(placed("pose", pose, "attributes", scale(size)));
    for (var layers : List.of(strings(), strings("cape"), strings("hat", "jacket", "left_sleeve"), strings("right_sleeve", "left_pants_leg", "right_pants_leg", "cape", "hat", "jacket", "left_sleeve")))
      for (var hand : List.of("left", "right", "third")) tags.add(placed("hidden_layers", layers, "main_hand", hand));
    var text = SpawnEggOracle.compound("text", "A line", "color", "red"); var usual = SpawnEggOracle.compound("translate", "entity.minecraft.mannequin.label");
    for (var words : new Tag[]{null, StringTag.valueOf("Plain"), text, usual}) for (var hide : new Boolean[]{null, false, true}) {
      var t = placed("immovable", hide != null, "Invulnerable", hide != null && hide, "NoGravity", hide == null);
      if (words != null) t.put("description", words); if (hide != null) t.putBoolean("hide_description", hide); tags.add(t);
    }
    var dressed = placed("CustomName", "Posed", "Health", FloatTag.valueOf(7.5f), "Rotation", SpawnEggOracle.list(FloatTag.valueOf(135), FloatTag.valueOf(20)),
        "equipment", SpawnEggOracle.compound("head", SpawnEggOracle.compound("id", "minecraft:iron_helmet", "count", IntTag.valueOf(1)), "mainhand", SpawnEggOracle.compound("id", "minecraft:stick", "count", IntTag.valueOf(3))));
    tags.add(dressed);
    for (var tag : tags) {
      var d = doll(tag); d.refreshDimensions(); var o = new JsonObject(); // as its first tick does
      o.addProperty("data", HangingOracle.hex(tag)); o.addProperty("save", HangingOracle.hex(HangingOracle.saved(d)));
      var meta = HangingOracle.buffer();
      ClientboundSetEntityDataPacket.STREAM_CODEC.encode(meta, new ClientboundSetEntityDataPacket(300, d.getEntityData().getNonDefaultValues()));
      o.addProperty("metadata", HangingOracle.hex(meta)); o.add("box", HangingOracle.box(d.getBoundingBox())); o.addProperty("eye", d.getEyeHeight());
      out.add(o);
    }
    return out;
  }

  static JsonArray hits() throws Exception {
    var out = new JsonArray(); var s = level.sources;
    var survivor = new BucketMobOracle.BucketPlayer(false); var creative = new BucketMobOracle.BucketPlayer(true);
    var zombie = MobAiOracle.mob("minecraft:zombie", level);
    for (Entity e : new Entity[]{survivor, creative, zombie}) e.setPos(6.5, 70.5, -10);
    var equipped = LivingEntity.class.getDeclaredMethod("detectEquipmentUpdates"); equipped.setAccessible(true);
    var sources = new LinkedHashMap<String, DamageSource>();
    sources.put("survivor", s.playerAttack(survivor)); sources.put("creative", s.playerAttack(creative)); sources.put("mob", s.mobAttack(zombie));
    sources.put("fall", s.fall()); sources.put("cactus", s.cactus()); sources.put("on_fire", s.onFire()); sources.put("magic", s.magic());
    sources.put("void", s.fellOutOfWorld()); sources.put("kill", s.genericKill());
    for (var name : sources.keySet()) for (int bits = 0; bits < 8; bits++) for (float amount : new float[]{1, 6.5f, 30}) {
      boolean immovable = (bits & 1) != 0, invulnerable = (bits & 2) != 0, armoured = (bits & 4) != 0;
      level.log = null; var e = doll(placed("immovable", immovable, "Invulnerable", invulnerable));
      if (armoured) { e.setItemSlot(EquipmentSlot.CHEST, new ItemStack(Items.DIAMOND_CHESTPLATE)); e.setItemSlot(EquipmentSlot.MAINHAND, new ItemStack(Items.APPLE, 2)); }
      equipped.invoke(e); e.setOnGround(true);
      var o = new JsonObject(); o.addProperty("source", name); o.addProperty("immovable", immovable); o.addProperty("invulnerable", invulnerable);
      o.addProperty("armoured", armoured); o.addProperty("amount", amount); var steps = new JsonArray();
      for (int n = 0; n < 5 && e.isAlive(); n++) {
        level.log = new JsonArray(); var step = new JsonObject();
        step.addProperty("hurt", e.hurtServer(level, sources.get(name), amount + n * 2)); step.addProperty("health", e.getHealth());
        var v = e.getDeltaMovement(); step.add("velocity", MobAiOracle.bits(v)); step.add("log", level.log); step.addProperty("eye", e.getEyeHeight());
        steps.add(step);
      }
      level.log = null; o.add("steps", steps); o.addProperty("worn", e.getItemBySlot(EquipmentSlot.MAINHAND).getCount()); out.add(o);
    }
    return out;
  }

  public static void main(String[] args) throws Exception {
    HangingOracle.boot(); level = HangingOracle.level;
    var out = new JsonObject(); out.add("saves", saves()); out.add("hits", hits());
    Files.writeString(Path.of(args[1]), new GsonBuilder().disableHtmlEscaping().serializeNulls().create().toJson(out) + "\n");
    System.out.println("PASS: " + args[0]);
  }
}
