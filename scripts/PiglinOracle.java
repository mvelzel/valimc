import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.BlockPos;
import net.minecraft.core.component.DataComponents;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.resources.Identifier;
import net.minecraft.world.entity.EquipmentSlot;
import net.minecraft.world.entity.Mob;
import net.minecraft.world.entity.ai.memory.MemoryModuleType;
import net.minecraft.world.entity.monster.hoglin.Hoglin;
import net.minecraft.world.entity.monster.piglin.AbstractPiglin;
import net.minecraft.world.entity.monster.piglin.Piglin;
import net.minecraft.world.item.ItemStack;
import net.minecraft.world.item.component.ChargedProjectiles;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.block.DoorBlock;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.block.state.properties.DoubleBlockHalf;
import net.minecraft.world.phys.Vec3;

/**
 * Piglins in a group (VMC-043n), in MobAiOracle's probe level and trace
 * format with HostileOracle's fields (equipment with wear and drop chances):
 * crossbows, hunting hoglins, doors on their way, what they pick up. Each
 * tick also a piglin's crossbow, its inventory and whether it hunted
 * recently. Also brutes, zoglins, hoglins in love, and all that turn outside
 * the Nether (VMC-043n1). `cases OUT` writes the traces `check_mob_ai.exs`
 * replays.
 */
public class PiglinOracle {
  static class Pack extends HostileOracle.Day {
    Pack() { }

    // A door's other half follows it (`DoorBlock.updateShape`).
    public boolean setBlock(BlockPos p, BlockState state, int flags, int recursion) {
      var old = getBlockState(p);
      super.setBlock(p, state, flags, recursion);
      if (!(old.getBlock() instanceof DoorBlock) || !state.is(old.getBlock()) || (flags & 16) != 0) return true;
      var other = old.getValue(DoorBlock.HALF) == DoubleBlockHalf.LOWER ? p.above() : p.below();
      var o = getBlockState(other);
      if (o.is(old.getBlock()) && o.getValue(DoorBlock.HALF) != old.getValue(DoorBlock.HALF) && o.getValue(DoorBlock.OPEN) != state.getValue(DoorBlock.OPEN))
        super.setBlock(other, o.setValue(DoorBlock.OPEN, state.getValue(DoorBlock.OPEN)), flags & -34, recursion - 1);
      return true;
    }

    // A brute at home, a mob some time outside the Nether, what a piglin
    // carries, a hoglin in love (VMC-043n1).
    void prepare(Mob m, int index) {
      super.prepare(m, index);
      for (var p : preps) if (p.index() == index) for (var flag : p.flags()) try {
        if (flag.equals("home")) m.getBrain().setMemory(MemoryModuleType.HOME, net.minecraft.core.GlobalPos.of(dimension(), m.blockPosition()));
        else if (flag.equals("love")) ((Hoglin)m).setInLoveTime(600);
        else if (flag.startsWith("overworld=")) {
          int time = Integer.parseInt(flag.substring(10));
          if (m instanceof Hoglin h) h.setTimeInOverworld(time); else ((AbstractPiglin)m).setTimeInOverworld(time);
        } else if (flag.startsWith("inventory=")) {
          var parts = flag.substring(10).split("\\*");
          ((Piglin)m).getInventory().addItem(new ItemStack(BuiltInRegistries.ITEM.getValue(Identifier.parse("minecraft:" + parts[0])), Integer.parseInt(parts[1])));
        }
      } catch (Exception e) { throw new RuntimeException(e); }
    }

    // A hoglin's child by its age and whether it stays; its orbs are AnimalOracle's.
    public boolean addFreshEntity(net.minecraft.world.entity.Entity e) {
      if (e instanceof net.minecraft.world.entity.ExperienceOrb) return true;
      if (!(e instanceof Hoglin h)) return super.addFreshEntity(e);
      var o = new JsonObject(); o.addProperty("add", "minecraft:hoglin"); o.add("position", MobAiOracle.bits(e.position()));
      var child = new JsonArray(); child.add(h.getAge()); child.add(h.isPersistenceRequired()); o.add("child", child);
      sounds.computeIfAbsent(current, k -> new ArrayList<>()).add(o);
      return true;
    }

    void record(Mob m, JsonObject row) throws Exception {
      super.record(m, row);
      var data = row.getAsJsonObject("data");
      if (m instanceof Hoglin h) {
        data.addProperty("age", h.getAge()); data.addProperty("in_love", h.getInLoveTime());
        data.addProperty("time_in_overworld", MobAiOracle.field(Hoglin.class, "timeInOverworld").getInt(h));
      }
      if (m instanceof AbstractPiglin p) data.addProperty("time_in_overworld", MobAiOracle.field(AbstractPiglin.class, "timeInOverworld").getInt(p));
      if (!(m instanceof Piglin p)) return;
      data.addProperty("charging", (boolean)p.getEntityData().get((net.minecraft.network.syncher.EntityDataAccessor<Boolean>)
          MobAiOracle.field(Piglin.class, "DATA_IS_CHARGING_CROSSBOW").get(null)));
      data.addProperty("charged", p.getMainHandItem().getOrDefault(DataComponents.CHARGED_PROJECTILES, ChargedProjectiles.EMPTY).itemCopies().toList().size());
      data.addProperty("hunted", p.getBrain().hasMemoryValue(MemoryModuleType.HUNTED_RECENTLY));
      data.addProperty("ate", p.getBrain().hasMemoryValue(MemoryModuleType.ATE_RECENTLY));
      var inventory = new JsonArray();
      for (var stack : p.getInventory()) if (!stack.isEmpty()) {
        var a = new JsonArray(); a.add(BuiltInRegistries.ITEM.getKey(stack.getItem()).toString()); a.add(stack.getCount()); inventory.add(a);
      }
      data.add("inventory", inventory);
    }
  }

  static MobAiOracle.Spawn piglin(double x, double z, float yaw, long seed, String held) {
    return new MobAiOracle.Spawn("minecraft:piglin", new Vec3(x, 64, z), yaw, seed, held == null ? Map.of() : Map.of("mainhand", "minecraft:" + held));
  }

  static MobAiOracle.Spawn hoglin(double x, double z, float yaw, long seed) {
    return new MobAiOracle.Spawn("minecraft:hoglin", new Vec3(x, 64, z), yaw, seed);
  }

  static MobAiOracle.Spawn mob(String type, double x, double z, float yaw, long seed) {
    return new MobAiOracle.Spawn("minecraft:" + type, new Vec3(x, 64, z), yaw, seed);
  }

  static MobAiOracle.Spawn baby(String type, double x, double z, float yaw, long seed) {
    return new MobAiOracle.Spawn("minecraft:" + type, new Vec3(x, 64, z), yaw, seed, Map.of("baby", true));
  }

  static final Map<String, String> AXE = Map.of("mainhand", "minecraft:golden_axe");
  /** How a mob starts, with flags of its own. */
  static HostileOracle.Prep prep(int index, Map<String, String> equipment, String... flags) {
    return new HostileOracle.Prep(index, equipment, false, true, 0, Set.of(flags));
  }

  static MobAiOracle.Drop drop(double x, double z, String item, int count) {
    return new MobAiOracle.Drop(new Vec3(x, 64, z), "minecraft:" + item, count);
  }

  static HostileOracle.Prep loot(int index, Map<String, String> equipment) { return new HostileOracle.Prep(index, equipment, false, true, 0); }

  static JsonObject cases(Pack level) throws Exception {
    var stone = Blocks.STONE.defaultBlockState();
    var floor = MobAiOracle.floor(63, 24, stone);
    var cases = new JsonArray();
    var noHits = List.<MobAiOracle.Hit>of();
    var noDrops = List.<MobAiOracle.Drop>of();
    var nobody = List.<MobAiOracle.Stand>of();
    // With a crossbow it stops eight blocks off, charges, aims and shoots.
    cases.add(HostileOracle.run(level, "crossbow", false, List.of(loot(0, Map.of())), floor, List.of(piglin(-6.5, -4.5, 0, 401L, "crossbow")),
      List.of(new MobAiOracle.Stand(new Vec3(5.5, 64, 4.5), "survival", null)), noHits, noDrops, 400));
    // Closer than five blocks it backs up while it does.
    cases.add(HostileOracle.run(level, "crossbow_close", false, List.of(loot(0, Map.of())), floor, List.of(piglin(.5, .5, 0, 409L, "crossbow")),
      List.of(new MobAiOracle.Stand(new Vec3(3.5, 64, 2.5), "survival", null)), noHits, noDrops, 300));
    // Two with crossbows and two with swords turn on a hoglin, kill it, and
    // hunt no more for a while.
    cases.add(HostileOracle.run(level, "hunt", false, List.of(loot(0, Map.of()), loot(1, Map.of()), loot(2, Map.of()), loot(3, Map.of())), floor,
      List.of(piglin(-6.5, 1.5, 270, 419L, "crossbow"), piglin(-5.5, -2.5, 270, 421L, "golden_sword"), piglin(-7.5, 4.5, 270, 431L, "golden_sword"),
        piglin(-8.5, -.5, 270, 433L, "crossbow"), hoglin(5.5, .5, 90, 439L)),
      nobody, noHits, noDrops, 700));
    // One among three hoglins: hit, it runs from them. At the edge of a
    // floor over nothing they throw it off, and look for it at the world's top.
    for (boolean edge : new boolean[]{false, true})
      cases.add(HostileOracle.run(level, edge ? "outnumbered_edge" : "outnumbered", false, List.of(loot(0, Map.of())), edge ? MobAiOracle.floor(63, 14, stone) : floor,
        List.of(piglin(-3.5, .5, 270, 443L, "golden_sword"), hoglin(4.5, .5, 90, 449L), hoglin(6.5, 3.5, 90, 457L), hoglin(6.5, -3.5, 90, 461L)),
        nobody, noHits, noDrops, edge ? 218 : 500));
    // A wither skeleton and a piglin in armour go for each other; its hits
    // wither the piglin, which goes on after it is dead.
    cases.add(HostileOracle.run(level, "wither_skeleton", false, List.of(loot(0, Map.of("chest", "minecraft:netherite_chestplate", "legs", "minecraft:netherite_leggings"))), floor,
      List.of(piglin(-3.5, .5, 270, 503L, "golden_sword"), new MobAiOracle.Spawn("minecraft:wither_skeleton", new Vec3(4.5, 64, .5), 90, 509L, Map.of("mainhand", "minecraft:stone_sword"))),
      nobody, noHits, noDrops, 400));
    // It puts on a golden helmet and takes up a golden sword; of leather and
    // iron boots it wears the better.
    cases.add(HostileOracle.run(level, "gear", false, List.of(loot(0, Map.of())), floor, List.of(piglin(.5, .5, 0, 463L, null)), nobody, noHits,
      List.of(drop(1.5, 1.5, "golden_helmet", 1), drop(-1.5, 1.5, "golden_sword", 1), drop(1.0, -1.0, "leather_boots", 1), drop(-1.0, -1.0, "iron_boots", 1)), 500));
    // All the nuggets it keeps, a porkchop only every ten seconds; a stick
    // is a weapon to an empty hand.
    cases.add(HostileOracle.run(level, "eats", false, List.of(loot(0, Map.of())), floor, List.of(piglin(.5, .5, 0, 463L, null)), nobody, noHits,
      List.of(drop(1.3, .5, "gold_nugget", 5), drop(.5, 1.3, "porkchop", 3), drop(-.3, .5, "stick", 2)), 400));
    // Gold it admires and keeps: a block goes to its inventory; an ingot
    // after it is bartered away.
    cases.add(HostileOracle.run(level, "admires", false, List.of(loot(0, Map.of("mainhand", "minecraft:golden_sword"))), floor, List.of(piglin(.5, .5, 0, 467L, null)),
      nobody, noHits, List.of(drop(2.5, 1.5, "gold_block", 1), drop(-2.5, -1.5, "gold_ingot", 2)), 900));
    // A baby takes what it is not to ignore, gold in hand.
    cases.add(HostileOracle.run(level, "baby_gold", false, List.of(loot(0, Map.of())), floor, List.of(new MobAiOracle.Spawn("minecraft:piglin", new Vec3(.5, 64, .5), 0, 479L, Map.of("baby", true))),
      nobody, noHits, List.of(drop(2.5, 1.5, "gold_ingot", 1), drop(-2.5, -1.5, "gold_ingot", 1), drop(1.5, -1.5, "leather", 1), drop(-1.5, 1.5, "golden_sword", 1)), 600));
    // A door between it and the player that hit it: it opens it and walks
    // through.
    var walled = new ArrayList<>(floor);
    var door = Blocks.OAK_DOOR.defaultBlockState();
    for (int x = -24; x <= 24; x++) for (int y = 64; y <= 66; y++) if (x != 0 || y == 66) walled.add(new MobAiOracle.Block(x, y, 4, stone));
    walled.add(new MobAiOracle.Block(0, 64, 4, door));
    walled.add(new MobAiOracle.Block(0, 65, 4, door.setValue(DoorBlock.HALF, DoubleBlockHalf.UPPER)));
    cases.add(HostileOracle.run(level, "door", false, List.of(loot(0, Map.of())), walled, List.of(piglin(1.5, -1.5, 0, 487L, "golden_sword")),
      List.of(new MobAiOracle.Stand(new Vec3(1.5, 64, 10.5), "survival", null)), List.of(new MobAiOracle.Hit(10, 0, 0, 1.0F)), noDrops, 300));
    // Hit while it admires, it lets go of the gold and fights; the group with
    // it turns on the player too.
    cases.add(HostileOracle.run(level, "hit_admiring", false, List.of(loot(0, Map.of()), loot(1, Map.of())), floor,
      List.of(piglin(.5, .5, 0, 491L, "golden_sword"), piglin(-4.5, 3.5, 90, 499L, "crossbow")),
      List.of(new MobAiOracle.Stand(new Vec3(5.5, 64, -6.5), "survival", null, "minecraft:golden_helmet")), List.of(new MobAiOracle.Hit(90, 0, 0, 1.0F)),
      List.of(drop(2.5, 1.5, "gold_ingot", 1)), 400));
    // VMC-043n1. A brute wanders about its home with a piglin and another
    // brute near it.
    cases.add(HostileOracle.run(level, "brute_home", false, List.of(prep(0, AXE, "home"), prep(1, Map.of("mainhand", "minecraft:golden_sword")), prep(2, AXE, "home")), floor,
      List.of(mob("piglin_brute", .5, .5, 0, 601L), piglin(3.5, 2.5, 0, 607L, null), mob("piglin_brute", -6.5, -5.5, 90, 613L)),
      List.of(new MobAiOracle.Stand(new Vec3(-3.5, 64, 6.5), "creative", null)), noHits, noDrops, 900));
    // It goes for a player in gold whom the piglin with it leaves alone; hit,
    // it calls the piglin to it.
    cases.add(HostileOracle.run(level, "brute_fight", false, List.of(prep(0, AXE, "home"), prep(1, Map.of("mainhand", "minecraft:golden_sword"))), floor,
      List.of(mob("piglin_brute", -5.5, .5, 270, 617L), piglin(-4.5, 3.5, 270, 619L, null)),
      List.of(new MobAiOracle.Stand(new Vec3(5.5, 64, .5), "survival", null, "minecraft:golden_helmet")), List.of(new MobAiOracle.Hit(20, 0, 0, 1.0F)), noDrops, 400));
    // Its nemesis, and an axe better than nothing; a sword it leaves.
    cases.add(HostileOracle.run(level, "brute_nemesis", false, List.of(prep(0, Map.of(), "home")), floor,
      List.of(mob("piglin_brute", -3.5, .5, 270, 631L), new MobAiOracle.Spawn("minecraft:wither_skeleton", new Vec3(8.5, 64, .5), 90, 641L, Map.of("mainhand", "minecraft:stone_sword"))),
      nobody, noHits, List.of(drop(-2.5, .5, "golden_sword", 1), drop(-2.5, 1.5, "golden_axe", 1)), 400));
    // A zoglin and a baby go for all but creepers and their own; a hit turns one.
    cases.add(HostileOracle.run(level, "zoglin_animals", false, List.of(), floor,
      List.of(mob("zoglin", .5, .5, 0, 643L), baby("zoglin", -4.5, 1.5, 0, 647L), mob("pig", 6.5, 4.5, 0, 653L), mob("pig", -7.5, 5.5, 0, 659L), mob("creeper", 3.5, -5.5, 0, 661L)),
      nobody, noHits, noDrops, 500));
    cases.add(HostileOracle.run(level, "zoglin_player", false, List.of(), floor,
      List.of(mob("zoglin", .5, .5, 0, 673L), baby("zoglin", -4.5, 1.5, 0, 677L), mob("pig", 2.5, 1.5, 0, 683L)),
      List.of(new MobAiOracle.Stand(new Vec3(-5.5, 64, 5.5), "survival", null)), List.of(new MobAiOracle.Hit(15, 0, 0, 1.0F)), noDrops, 300));
    // Two hoglins in love, and their child; near a warped fungus they are at peace.
    cases.add(HostileOracle.run(level, "hoglins_love", false, List.of(prep(0, Map.of(), "love"), prep(1, Map.of(), "love")), floor,
      List.of(hoglin(-3.5, .5, 0, 691L), hoglin(3.5, 1.5, 0, 701L)), nobody, noHits, noDrops, 300));
    // Outside the Nether: a piglin with gold in its hands and pockets, a
    // brute, a hoglin and a baby one, some seconds before they turn. (The
    // two are far apart: in vanilla one still looks for the other once it is gone.)
    MobAiOracle.zombify = true;
    cases.add(HostileOracle.run(level, "piglin_turns", false,
      List.of(prep(0, Map.of("mainhand", "minecraft:golden_sword"), "overworld=230", "inventory=gold_nugget*7"), prep(1, AXE, "home", "overworld=100")), floor,
      List.of(piglin(12.5, .5, 0, 709L, null), mob("piglin_brute", -10.5, 3.5, 0, 719L)), nobody, noHits, List.of(drop(13.5, .5, "gold_ingot", 1)), 240));
    cases.add(HostileOracle.run(level, "hoglins_turn", false, List.of(prep(0, Map.of(), "overworld=200"), prep(1, Map.of(), "overworld=180")), floor,
      List.of(hoglin(-12.5, .5, 0, 727L), baby("hoglin", 12.5, 1.5, 0, 733L)), nobody, noHits, noDrops, 150));
    MobAiOracle.zombify = false;
    var out = new JsonObject(); out.addProperty("version", "26.3");
    out.addProperty("server_sha1", "33680f5f2ac32864d6d7cf5e56a705fdb3e05f4c"); out.add("cases", cases);
    return out;
  }

  public static void main(String[] args) throws Exception {
    if (!args[0].equals("cases")) throw new IllegalArgumentException("usage: PiglinOracle cases OUT.json");
    var out = cases(MobAiOracle.setup(Pack.class));
    Files.writeString(Path.of(args[1]), new GsonBuilder().disableHtmlEscaping().serializeNulls().create().toJson(out));
    System.out.println("PASS: " + out.getAsJsonArray("cases").size() + " vanilla piglin traces (crossbow, close, hunt, outnumbered twice, wither skeleton, gear, eats, admires, baby gold, door, hit admiring, brutes, zoglins, love, turning).");
  }
}
