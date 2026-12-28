import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.*;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.sounds.*;
import net.minecraft.world.entity.*;
import net.minecraft.world.level.GameType;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.block.state.properties.*;
import net.minecraft.world.phys.*;

/**
 * What a player's steps and strokes sound like to others (VMC-042d): a player
 * that walks, jumps, sneaks, climbs, dives and swims by itself over a scene gives the
 * moves of its client; a second one gets them as `handleMovePlayer` gives them
 * to `Entity.move`, and ticks as the server's does. Its step, stroke, splash and chime
 * sounds of each move and each tick are written, for `check_player_steps.exs`.
 */
public class PlayerStepOracle {
  static class Ear extends MobAiOracle.Probe {
    Walker heard; JsonArray out;
    /** Else `doCheckFallDamage` finds the player at the edge of the world. */
    public boolean hasChunk(int x, int z) { return true; }
    public void playSeededSound(Entity except, double x, double y, double z, Holder<SoundEvent> s, SoundSource c, float v, float p, long seed) {
      if (out == null || except != heard) return;
      var name = s.value().location().getPath();
      if (!name.endsWith(".step") && !name.equals("entity.player.swim") && !name.startsWith("entity.player.splash") && !name.endsWith("amethyst_block.chime")) return;
      if (c != SoundSource.PLAYERS) throw new AssertionError(c);
      var row = new JsonArray(); row.add(BuiltInRegistries.SOUND_EVENT.getId(s.value()));
      row.add(Float.floatToRawIntBits(v)); row.add(Float.floatToRawIntBits(p)); out.add(row);
    }
  }

  static class Walker extends MobAiOracle.Fighter {
    Walker(Ear level, int n) { super(level, n, GameType.SURVIVAL); }
    public boolean hurtServer(net.minecraft.server.level.ServerLevel level, net.minecraft.world.damagesource.DamageSource source, float amount) { return false; }
    public void awardStat(net.minecraft.stats.Stat<?> stat, int count) {}
  }

  /** What the client holds for `ticks` ticks. */
  record Input(int ticks, float yaw, float pitch, boolean forward, boolean jump, boolean sneak, boolean sprint) {}

  static java.lang.reflect.Field walked, next;
  static Ear level; static JsonArray cases = new JsonArray();
  static final Map<String, Integer> heard = new TreeMap<>();

  static JsonArray vec(Vec3 v) { var a = new JsonArray(); a.add(v.x); a.add(v.y); a.add(v.z); return a; }

  static void place(Walker p, Vec3 at) throws Exception {
    p.absSnapTo(at.x, at.y, at.z, 0, 0); p.setDeltaMovement(Vec3.ZERO); p.setHealth(20);
  }

  static void hold(Walker p, Input in) {
    p.setYRot(in.yaw); p.setXRot(in.pitch); p.setShiftKeyDown(in.sneak); p.setSprinting(in.sprint);
  }

  static void scene(String name, List<MobAiOracle.Block> blocks, Vec3 at, boolean flying, List<Input> inputs) throws Exception {
    scene(name, blocks, at, flying, inputs, Map.of());
  }

  /** With base values of its attributes other than a player's (VMC-053r9). */
  static void scene(String name, List<MobAiOracle.Block> blocks, Vec3 at, boolean flying, List<Input> inputs, Map<String, Double> bases) throws Exception {
    level.blocks.clear(); level.entities.clear(); level.scans = new HashMap<>();
    for (var b : blocks) level.blocks.put(new BlockPos(b.x(), b.y(), b.z()), b.state());
    Walker client = new Walker(level, 1), server = new Walker(level, 2);
    level.heard = server; level.out = null;
    for (var p : List.of(client, server)) {
      place(p, at); p.getAbilities().flying = flying;
      for (var b : bases.entrySet()) p.getAttribute(BuiltInRegistries.ATTRIBUTE.get(net.minecraft.resources.Identifier.parse(b.getKey())).get()).setBaseValue(b.getValue());
    }
    var ticks = new JsonArray();
    boolean ground = false;
    for (var in : inputs) for (int i = 0; i < in.ticks; i++) {
      hold(client, in); client.setJumping(in.jump);
      client.xxa = 0; client.zza = in.forward ? (in.sneak ? .3f : 1f) * .98f : 0;
      client.setSpeed((float)client.getAttributeValue(net.minecraft.world.entity.ai.attributes.Attributes.MOVEMENT_SPEED));
      var before = client.position();
      client.tickCount++; client.tick();
      var row = new JsonObject();
      row.addProperty("yaw", in.yaw); row.addProperty("pitch", in.pitch);
      row.addProperty("sneak", in.sneak); row.addProperty("sprint", in.sprint);
      hold(server, in);
      var target = client.position();
      if (!target.equals(server.position()) || ground != client.onGround()) {
        ground = client.onGround();
        var start = server.position(); var delta = target.subtract(start);
        row.add("to", vec(target)); row.addProperty("ground", ground);
        level.out = new JsonArray();
        // `handlePlayerPositionChange`.
        if (server.onGround() && !ground && delta.y > 0) server.jumpFromGround();
        server.move(MoverType.PLAYER, delta);
        server.absSnapTo(target.x, target.y, target.z, in.yaw, in.pitch);
        server.setOnGroundWithMovement(ground, client.horizontalCollision, delta);
        server.updateFallDistanceAndCheckFallDamageForClientControlledEntity(delta, ground);
        if (delta.y > 0) server.resetFallDistance();
        row.add("moved", level.out);
      }
      // `ServerLevel.tickNonPassenger` counts it, then `tickPlayer`.
      server.tickCount++;
      var stood = server.position();
      level.out = new JsonArray();
      server.tick();
      row.add("ticked", level.out); level.out = null;
      server.absSnapTo(stood.x, stood.y, stood.z, in.yaw, in.pitch);
      row.add("velocity", vec(server.getDeltaMovement())); row.addProperty("walked", walked.getFloat(server));
      row.addProperty("next", next.getFloat(server)); row.addProperty("stands", server.onGround()); row.addProperty("swimming", server.isSwimming());
      row.addProperty("wet", server.isInWater());
      if (server.mainSupportingBlockPos.isPresent()) row.add("support", vec(Vec3.atLowerCornerOf(server.mainSupportingBlockPos.get())));
      row.addProperty("age", server.tickCount); row.addProperty("pose", server.getPose().getSerializedName());
      for (var key : List.of("moved", "ticked")) if (row.has(key)) for (var s : row.getAsJsonArray(key))
        heard.merge(name.replaceAll("[0-9]", "") + " " + BuiltInRegistries.SOUND_EVENT.byId(s.getAsJsonArray().get(0).getAsInt()).location().getPath(), 1, Integer::sum);
      ticks.add(row);
    }
    var c = new JsonObject(); c.addProperty("name", name); c.add("at", vec(at)); c.addProperty("flying", flying);
    var given = new JsonObject(); bases.forEach(given::addProperty); c.add("attributes", given);
    var rows = new JsonArray();
    for (var b : level.blocks.entrySet()) {
      var r = new JsonArray(); r.add(b.getKey().getX()); r.add(b.getKey().getY()); r.add(b.getKey().getZ());
      r.add(net.minecraft.world.level.block.Block.getId(b.getValue())); rows.add(r);
    }
    c.add("blocks", rows); c.add("ticks", ticks); cases.add(c);
  }

  static MobAiOracle.Block at(int x, int y, int z, BlockState s) { return new MobAiOracle.Block(x, y, z, s); }

  /** A floor of `r` around with `over` of each cell on it, walled in. */
  static List<MobAiOracle.Block> field(int r, java.util.function.BiFunction<Integer, Integer, List<BlockState>> columns) {
    var out = new ArrayList<MobAiOracle.Block>();
    for (int x = -r - 1; x <= r + 1; x++) for (int z = -r - 1; z <= r + 1; z++) {
      boolean wall = Math.abs(x) > r || Math.abs(z) > r;
      if (wall) { for (int y = 62; y < 70; y++) out.add(at(x, y, z, Blocks.BEDROCK.defaultBlockState())); continue; }
      out.add(at(x, 62, z, Blocks.STONE.defaultBlockState()));
      int y = 63; for (var s : columns.apply(x, z)) out.add(at(x, y++, z, s));
    }
    return out;
  }

  /** Wandering: the way held changes every few ticks. */
  static List<Input> wander(long seed, int ticks, float pitch, double jump, double sneak, double sprint) {
    var random = new Random(seed); var out = new ArrayList<Input>();
    float yaw = 0;
    for (int t = 0; t < ticks; ) {
      int n = 4 + random.nextInt(16); yaw += random.nextFloat(-100, 100);
      out.add(new Input(n, yaw, pitch < -90 ? random.nextFloat(-60, 60) : pitch, random.nextInt(8) > 0,
        random.nextDouble() < jump, random.nextDouble() < sneak, random.nextDouble() < sprint));
      t += n;
    }
    return out;
  }

  static BlockState of(net.minecraft.world.level.block.Block b) { return b.defaultBlockState(); }

  static BlockState named(String name) { return of(BuiltInRegistries.BLOCK.getValue(net.minecraft.resources.Identifier.parse(name))); }

  static void cases() throws Exception {
    BlockState air = of(Blocks.AIR), grass = of(Blocks.GRASS_BLOCK), stone = of(Blocks.STONE), water = of(Blocks.WATER);
    var start = new Vec3(.5, 64, .5);
    var floors = List.of(grass, stone, of(Blocks.SAND), of(Blocks.OAK_PLANKS), of(Blocks.GRAVEL), named("white_wool"),
      of(Blocks.AMETHYST_BLOCK), of(Blocks.SOUL_SAND), of(Blocks.SLIME_BLOCK), of(Blocks.HONEY_BLOCK), of(Blocks.NETHERITE_BLOCK), of(Blocks.OAK_LEAVES));
    java.util.function.BiFunction<Integer, Integer, List<BlockState>> plain = (x, z) -> List.of(floors.get(Math.floorMod(x / 2 * 5 + z / 2 * 7, floors.size())));
    for (int i = 0; i < 3; i++) scene("walk" + i, field(8, plain), start, false, wander(10 + i, 400, 0, 0, 0, .3));
    for (int i = 0; i < 3; i++) scene("jump" + i, field(8, plain), start, false, wander(20 + i, 400, 0, .4, 0, .5));
    for (int i = 0; i < 3; i++) scene("sneak" + i, field(8, plain), start, false, wander(30 + i, 400, 0, .3, .5, 0));
    scene("crystal", field(8, (x, z) -> List.of(of(Blocks.AMETHYST_BLOCK))), start, false, wander(35, 400, 0, .1, .1, .5));
    scene("fly", field(8, plain), new Vec3(.5, 64, .5), true, wander(36, 100, 0, 0, 0, 0));
    // What lies on the ground, sounding with it or instead of it.
    var covers = List.of(named("white_carpet"), of(Blocks.MOSS_CARPET), of(Blocks.SNOW), of(Blocks.PINK_PETALS), of(Blocks.WILDFLOWERS),
      of(Blocks.LEAF_LITTER), of(Blocks.PALE_MOSS_CARPET), of(Blocks.SHORT_GRASS), of(Blocks.LILY_PAD), of(Blocks.SCULK_VEIN).setValue(BlockStateProperties.DOWN, true),
      of(Blocks.SNOW).setValue(SnowLayerBlock.LAYERS, 3), of(Blocks.SMALL_AMETHYST_BUD), of(Blocks.NETHER_SPROUTS), of(Blocks.CRIMSON_ROOTS), of(Blocks.WARPED_ROOTS));
    java.util.function.BiFunction<Integer, Integer, List<BlockState>> covered = (x, z) -> List.of(
      floors.get(Math.floorMod(x / 2 + z / 2 * 3, 6)), covers.get(Math.floorMod(x / 2 * 7 + z / 2 * 4, covers.size())));
    for (int i = 0; i < 4; i++) scene("cover" + i, field(8, covered), start.add(0, .5, 0), false, wander(40 + i, 400, 0, .15, .1, .3));
    // Heights to step up and off: slabs, stairs, walls, fences, a block's rise.
    var rises = List.of(air, of(Blocks.STONE_SLAB), of(Blocks.OAK_STAIRS), air, named("white_carpet"), of(Blocks.OAK_SLAB), of(Blocks.STONE_STAIRS), of(Blocks.DIRT_PATH), of(Blocks.COBBLESTONE_WALL), of(Blocks.OAK_FENCE), of(Blocks.OAK_TRAPDOOR), of(Blocks.CAKE), stone);
    java.util.function.BiFunction<Integer, Integer, List<BlockState>> risen = (x, z) -> List.of(
      floors.get(Math.floorMod(x + z * 3, 6)), x == 0 && z == 0 ? air : rises.get(Math.floorMod(x * 7 + z * 4 + x * z, rises.size())));
    for (int i = 0; i < 5; i++) scene("rise" + i, field(8, risen), start, false, wander(50 + i, 500, 0, .5, .1, .4));
    // Tops of walls and fences.
    java.util.function.BiFunction<Integer, Integer, List<BlockState>> rails = (x, z) -> List.of(grass,
      Math.floorMod(x + z, 3) == 0 ? of(Blocks.COBBLESTONE_WALL) : Math.floorMod(x + z, 3) == 1 ? of(Blocks.OAK_FENCE) : of(Blocks.OAK_FENCE_GATE));
    for (int i = 0; i < 2; i++) scene("fence" + i, field(8, rails), new Vec3(.5, 65.5, .5), false, wander(60 + i, 400, 0, .1, .2, .3));
    // Powder snow to sink in, with ground between.
    java.util.function.BiFunction<Integer, Integer, List<BlockState>> snowy = (x, z) -> Math.floorMod(x / 3 + z / 3, 2) == 0
      ? List.of(of(Blocks.POWDER_SNOW), of(Blocks.POWDER_SNOW)) : List.of(stone);
    for (int i = 0; i < 2; i++) scene("powder" + i, field(8, snowy), new Vec3(3.5, 64, .5), false, wander(70 + i, 400, 0, .3, .1, .2));
    // Shafts of ladders, vines, scaffolding: up against the wall, and down.
    for (var climb : List.of(of(Blocks.LADDER), of(Blocks.VINE).setValue(BlockStateProperties.NORTH, true), of(Blocks.SCAFFOLDING), of(Blocks.WEEPING_VINES_PLANT))) {
      var shaft = new ArrayList<>(field(3, (x, z) -> List.of(grass)));
      for (int y = 64; y < 74; y++) for (int x = -1; x <= 1; x++) { shaft.add(at(x, y, -1, stone)); shaft.add(at(x, y, 0, climb)); }
      scene("climb_" + BuiltInRegistries.BLOCK.getKey(climb.getBlock()).getPath(), shaft, new Vec3(.5, 64, .4), false, List.of(
        new Input(60, 180, 0, true, true, false, false), new Input(15, 180, 0, false, false, true, false), new Input(20, 180, 0, true, false, false, false),
        new Input(40, 180, 0, false, false, false, false), new Input(20, 0, 0, true, false, false, false), new Input(60, 180, 0, true, true, false, false),
        new Input(20, 0, 0, true, false, false, false), new Input(20, 180, 0, true, false, false, false)));
    }
    // Puddles to wade, and a pool to swim in: at the top, under water, along the bottom.
    java.util.function.BiFunction<Integer, Integer, List<BlockState>> puddles = (x, z) -> List.of(floors.get(Math.floorMod(x / 2 * 5 + z / 2 * 7, floors.size())),
      Math.floorMod(x / 3 + z / 3, 2) == 0 ? water : air);
    for (int i = 0; i < 3; i++) scene("wade" + i, field(8, puddles), start, false, wander(80 + i, 400, 0, .2, .1, .4));
    java.util.function.BiFunction<Integer, Integer, List<BlockState>> pool = (x, z) -> List.of(floors.get(Math.floorMod(x / 2 * 5 + z / 2 * 7, floors.size())), water, water, water, water);
    for (int i = 0; i < 4; i++) scene("swim" + i, field(8, pool), new Vec3(.5, 66, .5), false, wander(90 + i, 500, -99, .4, .2, i < 2 ? .8 : .1));
    // Falls into water from ever higher, and a flight through puddles.
    for (int i = 0; i < 6; i++) scene("dive" + i, field(8, pool), new Vec3(.5, 69 + i * 8, .5), false, wander(110 + i, 120, -99, .4, .1, .5));
    scene("skim", field(8, puddles), start, true, wander(120, 200, 0, 0, 0, .5));
    // Bodies that jump, fall, step, slide, bounce and swim otherwise.
    for (int i = 0; i < 24; i++) {
      var random = new Random(200 + i); var bases = new TreeMap<String, Double>();
      double[][] ranges = {{0, 1.2}, {.005, .2}, {0, 2.2}, {0, 1.6}, {.2, 2.5}, {0, .95}, {0, 1}, {0, 1}, {.03, .25}};
      var names = List.of("jump_strength", "gravity", "step_height", "friction_modifier", "air_drag_modifier", "bounciness", "movement_efficiency", "water_movement_efficiency", "movement_speed");
      for (int k = 0; k < names.size(); k++) if (random.nextInt(3) == 0 || k == i % names.size())
        bases.put(names.get(k), random.nextDouble(ranges[k][0], ranges[k][1]));
      scene("able" + i, field(8, List.of(plain, risen, pool, puddles).get(i % 4)), i % 4 == 2 ? new Vec3(.5, 66, .5) : start, false,
        wander(200 + i, 300, i % 4 == 2 ? -99 : 0, .4, .2, .4), bases);
    }
    // Under a low roof it crouches without sneaking.
    java.util.function.BiFunction<Integer, Integer, List<BlockState>> low = (x, z) -> List.of(floors.get(Math.floorMod(x / 2 + z / 2, 6)), air, x > 1 ? of(Blocks.STONE_SLAB).setValue(SlabBlock.TYPE, SlabType.TOP) : air);
    for (int i = 0; i < 2; i++) scene("low" + i, field(8, low), start, false, wander(100 + i, 400, 0, .2, .3, .2));
  }

  public static void main(String[] args) throws Exception {
    level = MobAiOracle.setup(Ear.class);
    walked = MobAiOracle.field(Entity.class, "moveDist"); next = MobAiOracle.field(Entity.class, "nextStep");
    cases();
    Files.writeString(Path.of(args[0]), new Gson().toJson(cases));
    heard.forEach((k, v) -> System.out.println(v + " " + k));
    System.out.println("PASS: " + cases.size() + " scenes a player walks, " + heard.values().stream().mapToInt(i -> i).sum() + " sounds of its steps");
  }
}
