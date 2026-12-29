import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.BlockPos;
import net.minecraft.core.Holder;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.core.registries.Registries;
import net.minecraft.resources.Identifier;
import net.minecraft.resources.ResourceKey;
import net.minecraft.sounds.SoundEvent;
import net.minecraft.sounds.SoundSource;
import net.minecraft.world.damagesource.DamageSource;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.monster.cubemob.SulfurCube;
import net.minecraft.world.item.ItemStack;
import net.minecraft.world.item.Items;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.gameevent.GameEvent;
import net.minecraft.world.phys.Vec3;

/**
 * Sulfur cubes (VMC-043m6) ticking whole, in MobAiOracle's probe level and
 * trace format (`MobAiOracle.run`): hopping about, after food and blocks,
 * swallowing, sheared, growing up; and as a ball of each kind of block:
 * bouncing, sliding, floating, pushed, hit, lit and exploding.
 * `cases OUT` writes the traces `check_mob_ai.exs` replays.
 */
public class SulfurCubeOracle {
  /** What a scene sets on cube `index`: its size, age, block, fuse and speed. */
  record Prep(int index, int size, int age, String block, int fuse, Vec3 velocity) {
    Prep(int index, int size, String block) { this(index, size, 0, block, -1, Vec3.ZERO); }
    Prep(int index, String block, Vec3 velocity) { this(index, 2, 0, block, -1, velocity); }
  }

  /**
   * At the start of tick `tick`, to mob `index`: `hurt` by a source of type
   * `what` at `from` (null: nowhere), `feed` one of the item `what`, `shear`
   * or `light` it.
   */
  record Act(int tick, int index, String kind, String what, float amount, Vec3 from) {
    Act(int tick, int index, String kind, String what) { this(tick, index, kind, what, 0, null); }
  }

  static class Cave extends MobAiOracle.Probe {
    List<Prep> preps; List<Act> acts; List<Vec3> speeds; boolean defused; Vec3 boat;

    public void explode(Entity source, DamageSource damage, net.minecraft.world.level.ExplosionDamageCalculator calc,
        double x, double y, double z, float radius, boolean fire, net.minecraft.world.level.Level.ExplosionInteraction interaction,
        net.minecraft.core.particles.ParticleOptions small, net.minecraft.core.particles.ParticleOptions large,
        net.minecraft.util.random.WeightedList<net.minecraft.core.particles.ExplosionParticleInfo> particles, Holder<SoundEvent> sound) {
      var o = new JsonObject(); o.addProperty("explode", Float.floatToRawIntBits(radius));
      var at = new JsonArray(); at.add(MobAiOracle.bits(x)); at.add(MobAiOracle.bits(y)); at.add(MobAiOracle.bits(z)); o.add("at", at);
      sounds.computeIfAbsent(current, k -> new ArrayList<>()).add(o);
    }

    public void gameEvent(Holder<GameEvent> e, Vec3 p, GameEvent.Context c) {
      var name = e.unwrapKey().orElseThrow().identifier().getPath();
      if (!(c.sourceEntity() instanceof SulfurCube cube) || !(name.equals("bounce") || name.equals("prime_fuse"))) return;
      var o = new JsonObject(); o.addProperty("game_event", name);
      sounds.computeIfAbsent(cube, k -> new ArrayList<>()).add(o);
    }

    void stand(MobAiOracle.Fighter f, int index) throws Exception {
      MobAiOracle.field(Entity.class, "lastKnownSpeed").set(f, index < speeds.size() ? speeds.get(index) : Vec3.ZERO);
      if (boat == null) return;
      // It sits in a boat, which is not in the level.
      var ridden = EntityTypes.OAK_BOAT.create(this, EntitySpawnReason.LOAD); ridden.setPos(boat);
      MobAiOracle.field(Entity.class, "vehicle").set(f, ridden);
      MobAiOracle.field(Entity.class, "lastKnownSpeed").set(ridden, speeds.get(index));
    }

    void prepare(Mob m, int index) {
      if (!(m instanceof SulfurCube c)) return;
      try {
        for (var p : preps) if (p.index == index) {
          c.setSize(p.size, true);
          c.setAge(p.age);
          if (p.block != null) equip(c, p.block);
          if (p.fuse >= 0) {
            MobAiOracle.field(SulfurCube.class, "fuse").setInt(c, p.fuse);
            c.getEntityData().set((net.minecraft.network.syncher.EntityDataAccessor<Integer>)MobAiOracle.field(SulfurCube.class, "MAX_FUSE").get(null), p.fuse);
          }
          c.setDeltaMovement(p.velocity);
        }
      } catch (Exception e) { throw new RuntimeException(e); }
    }

    static ItemStack stack(String item) { return new ItemStack(BuiltInRegistries.ITEM.getValue(Identifier.parse(item))); }

    // Swallowed before its first tick, silently.
    static void equip(SulfurCube c, String item) { c.setItemSlot(EquipmentSlot.BODY, stack(item)); }

    void before(int tick, List<Mob> mobs) {
      for (var a : acts) if (a.tick == tick) {
        var m = mobs.get(a.index); current = m;
        switch (a.kind) {
          case "hurt" -> {
            var type = registryAccess().lookupOrThrow(Registries.DAMAGE_TYPE).getOrThrow(ResourceKey.create(Registries.DAMAGE_TYPE, Identifier.parse(a.what)));
            m.hurtServer(this, new DamageSource(type, a.from), a.amount);
          }
          case "feed" -> ((SulfurCube)m).equipItem(stack(a.what));
          case "shear" -> ((SulfurCube)m).shear(this, SoundSource.PLAYERS, new ItemStack(Items.SHEARS));
          case "light" -> ((SulfurCube)m).primeTime(false);
          default -> throw new AssertionError(a.kind);
        }
      }
    }

    void record(Mob m, JsonObject row) {
      row.addProperty("removed", m.isRemoved());
    }

    void scene(JsonObject out) {
      var as = new JsonArray();
      for (var a : acts) {
        var o = new JsonObject(); o.addProperty("tick", a.tick); o.addProperty("mob", a.index); o.addProperty("kind", a.kind); o.addProperty("what", a.what);
        o.addProperty("amount", Float.floatToRawIntBits(a.amount)); o.add("from", a.from == null ? JsonNull.INSTANCE : MobAiOracle.bits(a.from)); as.add(o);
      }
      out.add("acts", as);
      var ps = out.getAsJsonArray("players");
      for (int i = 0; i < ps.size() && i < speeds.size(); i++) ps.get(i).getAsJsonObject().add("movement", MobAiOracle.bits(speeds.get(i)));
      if (boat != null) for (var p : ps) p.getAsJsonObject().add("boat", MobAiOracle.bits(boat));
      for (var p : preps) {
        var start = out.getAsJsonArray("mobs").get(p.index).getAsJsonObject().getAsJsonObject("start");
        start.add("velocity", MobAiOracle.bits(p.velocity));
      }
      out.addProperty("tnt_explodes", !defused);
    }
  }

  static JsonObject run(Cave level, String name, List<Prep> preps, List<Act> acts, List<Vec3> speeds, List<MobAiOracle.Block> blocks,
      List<MobAiOracle.Spawn> spawns, List<MobAiOracle.Stand> stands, List<MobAiOracle.Hit> hits, List<MobAiOracle.Drop> drops, int ticks) throws Exception {
    level.preps = preps; level.acts = acts; level.speeds = speeds;
    level.rules.set(net.minecraft.world.level.gamerules.GameRules.TNT_EXPLODES, !level.defused, null);
    return MobAiOracle.run(level, name, blocks, spawns, stands, hits, drops, ticks);
  }

  static MobAiOracle.Spawn cube(double x, double y, double z, long seed) { return new MobAiOracle.Spawn("minecraft:sulfur_cube", new Vec3(x, y, z), 30, seed); }
  static MobAiOracle.Stand stand(double x, double y, double z, String mode, String item) { return new MobAiOracle.Stand(new Vec3(x, y, z), mode, item); }
  static MobAiOracle.Drop drop(double x, double y, double z, String item, int count) { return new MobAiOracle.Drop(new Vec3(x, y, z), item, count, false); }

  /** One block of each archetype and one of none. */
  static final List<String> KINDS = List.of("minecraft:tnt", "minecraft:magma_block", "minecraft:oak_planks", "minecraft:mycelium", "minecraft:blue_ice",
      "minecraft:honeycomb_block", "minecraft:white_wool", "minecraft:soul_sand", "minecraft:dirt", "minecraft:tube_coral_block", "minecraft:iron_block",
      "minecraft:andesite");

  static JsonObject cases(Cave level) throws Exception {
    var stone = Blocks.STONE.defaultBlockState();
    var floor = MobAiOracle.floor(63, 20, stone);
    var cases = new JsonArray();
    var idle = List.<Act>of(); var still = List.<Vec3>of(); var alone = List.<MobAiOracle.Stand>of();
    var unhit = List.<MobAiOracle.Hit>of(); var empty = List.<MobAiOracle.Drop>of();
    // Empty ones hop about, big and small.
    cases.add(run(level, "sulfur_cube_hop", List.of(new Prep(0, 2, null)), idle, still, floor, List.of(cube(.5, 64, .5, 901L)), alone, unhit, empty, 600));
    cases.add(run(level, "sulfur_cube_small", List.of(new Prep(0, 1, -24000, null, -1, Vec3.ZERO)), idle, still, floor, List.of(cube(.5, 66, .5, 907L)), alone, unhit, empty, 600));
    // A small one grows up.
    cases.add(run(level, "sulfur_cube_grow", List.of(new Prep(0, 1, -60, null, -1, Vec3.ZERO)), idle, still, floor, List.of(cube(.5, 64, .5, 911L)), alone, unhit, empty, 200));
    // After a player with what it eats or swallows, not what it does not.
    cases.add(run(level, "sulfur_cube_tempt_small", List.of(new Prep(0, 1, -24000, null, -1, Vec3.ZERO)), idle, still, floor, List.of(cube(.5, 64, .5, 919L)),
      List.of(stand(6.5, 64, 4.5, "survival", "minecraft:slime_ball")), unhit, empty, 300));
    cases.add(run(level, "sulfur_cube_tempt_big", List.of(new Prep(0, 2, null)), idle, still, floor, List.of(cube(.5, 64, .5, 929L)),
      List.of(stand(-6.5, 64, 4.5, "survival", "minecraft:dirt")), unhit, empty, 300));
    cases.add(run(level, "sulfur_cube_not_tempted", List.of(new Prep(0, 2, null)), idle, still, floor, List.of(cube(.5, 64, .5, 937L)),
      List.of(stand(-6.5, 64, 4.5, "survival", "minecraft:stick")), unhit, empty, 200));
    // To a block that lies about, which it swallows; a small one does not.
    cases.add(run(level, "sulfur_cube_search", List.of(new Prep(0, 2, null)), idle, still, floor, List.of(cube(.5, 64, .5, 941L)), alone, unhit,
      List.of(drop(-5.5, 64, 3.5, "minecraft:oak_planks", 3), drop(4.5, 64, 2.5, "minecraft:stick", 1)), 500));
    cases.add(run(level, "sulfur_cube_search_small", List.of(new Prep(0, 1, -24000, null, -1, Vec3.ZERO)), idle, still, floor, List.of(cube(.5, 64, .5, 947L)), alone, unhit,
      List.of(drop(-1.5, 64, 1.5, "minecraft:oak_planks", 3)), 200));
    // Fed, given another, sheared, and at the same item again after its wait.
    cases.add(run(level, "sulfur_cube_feed", List.of(new Prep(0, 2, null)), List.of(new Act(30, 0, "feed", "minecraft:oak_planks"), new Act(60, 0, "feed", "minecraft:blue_ice"),
        new Act(100, 0, "shear", null)), still, floor, List.of(cube(.5, 64, .5, 953L)), alone, unhit, List.of(drop(1.5, 64, 1.5, "minecraft:dirt", 1)), 500));
    // Each kind: thrown, landing, sliding, against a wall.
    var wall = MobAiOracle.scene(floor, MobAiOracle.box(6, 64, -6, 6, 68, 6, stone));
    for (var kind : KINDS)
      cases.add(run(level, "sulfur_cube_thrown_" + kind.substring(10), List.of(new Prep(0, kind, new Vec3(.55, .4, .12))), idle, still, wall,
        List.of(cube(.5, 65, .5, 967L)), alone, unhit, empty, kind.endsWith("oak_planks") ? 110 : 160));
    // A cold one freezes the still water it comes near on the ground, not what has a block above it;
    // one that slides as fast without the cold does not.
    var pools = new ArrayList<MobAiOracle.Block>(floor);
    for (int x = -18; x <= 18; x += 3) for (int z = -18; z <= 18; z += 3) pools.addAll(MobAiOracle.box(x, 63, z, x, 63, z, Blocks.WATER.defaultBlockState()));
    pools.addAll(MobAiOracle.box(3, 64, 3, 3, 64, 3, Blocks.STONE_BUTTON.defaultBlockState()));
    var pooled = MobAiOracle.scene(pools);
    for (var kind : List.of("minecraft:blue_ice", "minecraft:packed_ice"))
      cases.add(run(level, "sulfur_cube_freezes_" + kind.substring(10), List.of(new Prep(0, kind, new Vec3(.35, .2, .22))), idle, still, pooled,
        List.of(cube(.5, 65, .5, 1117L)), alone, unhit, empty, 120));
    // Falling far, on stone, on what bounces and on what does not.
    var pads = MobAiOracle.scene(floor, MobAiOracle.box(-2, 64, -2, 2, 64, 2, Blocks.SLIME_BLOCK.defaultBlockState()));
    for (var kind : List.of("minecraft:oak_planks", "minecraft:andesite", "minecraft:iron_block"))
      for (var ground : List.of(floor, pads))
        cases.add(run(level, "sulfur_cube_fall_" + kind.substring(10) + (ground == pads ? "_slime" : ""), List.of(new Prep(0, kind, Vec3.ZERO)), idle, still, ground,
          List.of(cube(.5, 74, .5, 971L)), alone, unhit, empty, 160));
    // In water and in lava each floats or sinks.
    var lake = MobAiOracle.scene(MobAiOracle.floor(57, 10, stone), MobAiOracle.box(-10, 58, -10, 10, 62, 10, Blocks.WATER.defaultBlockState()));
    var hell = MobAiOracle.scene(MobAiOracle.floor(57, 10, stone), MobAiOracle.box(-10, 58, -10, 10, 60, 10, Blocks.LAVA.defaultBlockState()));
    for (var kind : List.of("minecraft:oak_planks", "minecraft:iron_block", "minecraft:white_wool"))
      cases.add(run(level, "sulfur_cube_water_" + kind.substring(10), List.of(new Prep(0, kind, new Vec3(.2, 0, .1))), idle, still, lake,
        List.of(cube(.5, 61, .5, 977L)), alone, unhit, empty, 200));
    cases.add(run(level, "sulfur_cube_lava", List.of(new Prep(0, "minecraft:oak_planks", new Vec3(.2, 0, .1))), idle, still, hell, List.of(cube(.5, 60, .5, 983L)), alone, unhit, empty, 28));
    cases.add(run(level, "sulfur_cube_swim", List.of(new Prep(0, 2, null)), idle, still, lake, List.of(cube(.5, 60, .5, 991L)), alone, unhit, empty, 300));
    // Pushed by players that walk into it, each block as it goes; a hot one hurts them.
    for (var kind : KINDS)
      cases.add(run(level, "sulfur_cube_pushed_" + kind.substring(10), List.of(new Prep(0, 2, kind)), idle, List.of(new Vec3(.2, 0, .05), new Vec3(0, 0, 0)), floor,
        List.of(cube(.5, 64, .5, 997L)), List.of(stand(-.3, 64, .2, "survival", null), stand(.7, 64, -.8, "adventure", null)), unhit, empty, 60));
    level.boat = new Vec3(-.6, 63.8, .3);
    cases.add(run(level, "sulfur_cube_boat", List.of(new Prep(0, 2, "minecraft:blue_ice")), idle, List.of(new Vec3(.35, 0, .05)), floor,
      List.of(cube(.5, 64, .5, 1109L)), List.of(stand(-.6, 64, .3, "survival", null)), unhit, empty, 60));
    level.boat = null;
    // Hit by a player, from above, level and askew (planks fly off the floor after 50 ticks).
    int seed = 1009;
    for (var kind : List.of("minecraft:oak_planks", "minecraft:iron_block", "minecraft:honeycomb_block", "minecraft:tnt")) {
      int n = 0;
      for (var s : List.of(new MobAiOracle.Stand(new Vec3(-2, 64, .5), "survival", null, null, -90, 20), new MobAiOracle.Stand(new Vec3(1.7, 66, 2.1), "survival", null, null, 150, 55),
          new MobAiOracle.Stand(new Vec3(-1.4, 64, -1.2), "survival", null, null, -35, 5)))
        cases.add(run(level, "sulfur_cube_hit_" + kind.substring(10) + "_" + ++n, List.of(new Prep(0, 2, kind)), idle, still, floor, List.of(cube(.5, 64, .5, seed++)), List.of(s),
          List.of(new MobAiOracle.Hit(5, 0, 0, 1.0F), new MobAiOracle.Hit(16, 0, 0, 7.0F)), empty, kind.endsWith("oak_planks") ? 50 : 90));
    }
    // An empty one is hurt, and so is one with a block by what it does not shrug off.
    cases.add(run(level, "sulfur_cube_hurt", List.of(new Prep(0, 2, null)), idle, still, floor, List.of(cube(.5, 64, .5, 1021L)), List.of(stand(-2, 64, .5, "survival", null)),
      List.of(new MobAiOracle.Hit(20, 0, 0, 3.0F), new MobAiOracle.Hit(50, 0, 0, 1.0F)), empty, 200));
    cases.add(run(level, "sulfur_cube_harmed", List.of(new Prep(0, 2, "minecraft:dirt")), List.of(new Act(10, 0, "hurt", "minecraft:in_wall", 1, null), new Act(30, 0, "hurt", "minecraft:lava", 2, null),
      new Act(50, 0, "hurt", "minecraft:explosion", 5, new Vec3(3, 64, 1)), new Act(80, 0, "hurt", "minecraft:out_of_world", 3, null)), still, floor,
      List.of(cube(.5, 64, .5, 1031L)), alone, unhit, empty, 120));
    // Lit: by hand, by fire, by an explosion, by power; and not while TNT does not explode.
    cases.add(run(level, "sulfur_cube_lit", List.of(new Prep(0, 2, "minecraft:tnt")), List.of(new Act(10, 0, "light", null), new Act(40, 0, "hurt", "minecraft:in_fire", 1, null)), still, floor,
      List.of(cube(.5, 64, .5, 1033L)), alone, unhit, empty, 160));
    cases.add(run(level, "sulfur_cube_fire", List.of(new Prep(0, 2, "minecraft:tnt")), List.of(new Act(5, 0, "hurt", "minecraft:in_fire", 1, null)), still, floor,
      List.of(cube(.5, 64, .5, 1039L)), alone, unhit, empty, 140));
    cases.add(run(level, "sulfur_cube_chain", List.of(new Prep(0, 2, "minecraft:tnt")), List.of(new Act(5, 0, "hurt", "minecraft:explosion", 12, new Vec3(3, 64, 1))), still, floor,
      List.of(cube(.5, 64, .5, 1049L)), alone, unhit, empty, 80));
    var powered = MobAiOracle.scene(floor, MobAiOracle.box(2, 64, 0, 2, 64, 0, Blocks.REDSTONE_BLOCK.defaultBlockState()));
    cases.add(run(level, "sulfur_cube_powered", List.of(new Prep(0, "minecraft:tnt", new Vec3(.3, .2, 0))), idle, still, powered, List.of(cube(-.5, 64, .5, 1051L)), alone, unhit, empty, 200));
    cases.add(run(level, "sulfur_cube_fused", List.of(new Prep(0, 2, 0, "minecraft:tnt", 12, new Vec3(.1, .3, 0))), idle, still, floor, List.of(cube(.5, 64, .5, 1061L)), alone, unhit, empty, 30));
    level.defused = true;
    cases.add(run(level, "sulfur_cube_defused", List.of(new Prep(0, 2, "minecraft:tnt")), List.of(new Act(5, 0, "hurt", "minecraft:in_fire", 1, null)), still, powered,
      List.of(cube(1.5, 64, .5, 1063L)), alone, unhit, empty, 60));
    level.defused = false;
    // Two of them touch, a hot one a pig, and one in a crowd.
    cases.add(run(level, "sulfur_cube_two", List.of(new Prep(0, 2, "minecraft:magma_block"), new Prep(1, "minecraft:oak_planks", new Vec3(-.2, .1, 0))), idle, still, floor,
      List.of(cube(.5, 64, .5, 1069L), cube(3.5, 64, .5, 1087L)), alone, unhit, empty, 200));
    cases.add(run(level, "sulfur_cube_hot_pig", List.of(new Prep(0, "minecraft:magma_block", new Vec3(.3, 0, 0))), idle, still, floor,
      List.of(cube(.5, 64, .5, 1091L), new MobAiOracle.Spawn("minecraft:pig", new Vec3(2.2, 64, .5), 0, 1093L, Map.of())), alone, unhit, empty, 80));
    cases.add(run(level, "sulfur_cube_hot_player", List.of(new Prep(0, 2, "minecraft:magma_block")), idle, still, floor,
      List.of(cube(.5, 64, .5, 1103L)), List.of(stand(.2, 64, .5, "survival", null)), unhit, empty, 60));
    // It dies.
    cases.add(run(level, "sulfur_cube_dies", List.of(new Prep(0, 2, null)), List.of(new Act(15, 0, "hurt", "minecraft:generic", 40, null)), still, floor,
      List.of(cube(.5, 64, .5, 1097L)), alone, unhit, empty, 30));
    var out = new JsonObject(); out.addProperty("version", Pin.VERSION);
    out.addProperty("server_sha1", Pin.SERVER_SHA1); out.add("cases", cases);
    return out;
  }

  public static void main(String[] args) throws Exception {
    if (!args[0].equals("cases")) throw new IllegalArgumentException("usage: SulfurCubeOracle cases OUT.json");
    var level = MobAiOracle.setup(Cave.class);
    // The archetypes name the damage types of the data they were read with: they get the level's tags.
    var bind = Holder.Reference.class.getDeclaredMethod("bindTags", Collection.class); bind.setAccessible(true);
    for (var kind : level.registryAccess().lookupOrThrow(Registries.SULFUR_CUBE_ARCHETYPE))
      if (kind.contactDamage().isPresent()) {
        var type = kind.contactDamage().get().damageType();
        bind.invoke(type, level.registryAccess().lookupOrThrow(Registries.DAMAGE_TYPE).getOrThrow(type.unwrapKey().orElseThrow()).tags().toList());
      }
    var out = cases(level);
    var text = new GsonBuilder().disableHtmlEscaping().serializeNulls().create().toJson(out);
    Files.writeString(java.nio.file.Path.of(args[1]), text);
    // The scenes must show it swallow, bounce, explode and burn.
    for (var needed : List.of("\"take\"", "\"minecraft:item\"", "\"explode\"", "\"prime_fuse\"", "entity.sulfur_cube.bounce", "entity.sulfur_cube.absorb", "entity.sulfur_cube.eject",
        "entity.small_sulfur_cube.jump", "entity.sulfur_cube.jump", "sulfur_cube_hot", "\"state\":" + net.minecraft.world.level.block.Block.getId(Blocks.FROSTED_ICE.defaultBlockState()), ".push\"", ".hit\"", "\"block\":null"))
      if (System.getProperty("valimc.tag_pack") == null && !text.contains(needed)) throw new AssertionError("no scene shows " + needed);
    for (var c : out.getAsJsonArray("cases")) {
      var o = c.getAsJsonObject(); int heard = 0, hits = 0; boolean gone = false; var last = "";
      for (var t : o.getAsJsonArray("ticks")) {
        var r = t.getAsJsonArray().get(0).getAsJsonObject(); heard += r.getAsJsonArray("sounds").size(); hits += r.getAsJsonArray("hits").size();
        gone = r.get("removed").getAsBoolean(); last = String.valueOf(r.getAsJsonObject("data").get("block"));
      }
      System.out.println(o.get("name").getAsString() + ": " + heard + " heard, " + hits + " hits, " + (gone ? "gone" : "holds " + last));
    }
    System.out.println("PASS: " + out.getAsJsonArray("cases").size() + " vanilla traces of sulfur cubes");
  }
}
