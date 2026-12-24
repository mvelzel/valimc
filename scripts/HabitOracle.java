import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.BlockPos;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.resources.Identifier;
import net.minecraft.world.Difficulty;
import net.minecraft.world.DifficultyInstance;
import net.minecraft.world.effect.MobEffects;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.ai.village.poi.PoiTypes;
import net.minecraft.world.entity.monster.Creeper;
import net.minecraft.world.entity.monster.illager.Illusioner;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.state.properties.DoubleBlockHalf;
import net.minecraft.world.phys.*;

/**
 * Small habits of mobs (VMC-043n3) in MobAiOracle's probe level and trace
 * format (`MobAiOracle.run`): illusioners casting and shooting, zombies going
 * through a village by night, dolphins after a player's boat or nautilus, a
 * creeper's fuse as it falls, and mobs without AI keeping a push. `cases OUT`
 * writes the traces `check_mob_ai.exs` replays.
 */
public class HabitOracle {
  /** A player at the helm of a `drive` that goes `step` a tick from `from` until tick `until`. */
  record Voyage(String drive, Vec3 from, Vec3 step, int until) {}

  static class Scene extends IllagerOracle.Scene {
    Difficulty hardness;
    boolean village;
    JsonArray claims;
    Voyage voyage;
    Entity vessel;
    MobAiOracle.Fighter helm;
    Scene() { }

    public Difficulty getDifficulty() { return hardness == null ? Difficulty.NORMAL : hardness; }
    public DifficultyInstance getCurrentDifficultyAt(BlockPos p) { return new DifficultyInstance(getDifficulty(), 0L, 0L, 0.0F); }

    void stand(MobAiOracle.Fighter f, int index) { helm = f; }

    void prepare(Mob m, int index) {
      try {
        if (index == 0 && village) {
          // Every point of interest is claimed: a village.
          poi = VillageOracle.poiManager(this);
          claims = new JsonArray();
          for (var e : blocks.entrySet())
            PoiTypes.forState(e.getValue()).ifPresent(t -> {
              var at = e.getKey().immutable();
              poi.add(at, t);
              poi.take(h -> true, (h, q) -> q.equals(at), at, 1);
              claims.add(MobAiOracle.cell(at));
            });
        }
      } catch (Exception e) { throw new RuntimeException(e); }
      super.prepare(m, index);
    }

    /** The vessel and its driver go on a step, then the mobs tick. */
    void before(int t) throws Exception {
      if (voyage == null) return;
      var player = players().get(0);
      if (t == 0) {
        vessel = BuiltInRegistries.ENTITY_TYPE.getValue(Identifier.parse(voyage.drive)).create(this, EntitySpawnReason.COMMAND);
        // A tame nautilus goes where its rider wants it to once it is saddled.
        if (vessel instanceof net.minecraft.world.entity.animal.nautilus.AbstractNautilus m) {
          m.setTame(true, false);
          m.setItemSlot(EquipmentSlot.SADDLE, new net.minecraft.world.item.ItemStack(net.minecraft.world.item.Items.SADDLE));
        }
        MobAiOracle.field(Entity.class, "passengers").set(vessel, com.google.common.collect.ImmutableList.of(player));
        for (var p : List.of(player, helm)) MobAiOracle.field(Entity.class, "vehicle").set(p, vessel);
        entities.add(vessel);
      }
      boolean moves = t < voyage.until;
      var at = voyage.from.add(voyage.step.scale(Math.min(t + 1, voyage.until)));
      vessel.setPos(at);
      player.setPos(at.add(0, .1875, 0));
      MobAiOracle.field(Entity.class, "lastKnownSpeed").set(player, moves ? voyage.step : Vec3.ZERO);
    }

    // The vessel neither pushes nor is pushed: the scene is about following it.
    public List<Entity> getEntities(Entity except, AABB box, java.util.function.Predicate<? super Entity> test) {
      return super.getEntities(except, box, e -> e != vessel && test.test(e));
    }

    void record(Mob m, JsonObject row) throws Exception {
      super.record(m, row);
      var data = row.getAsJsonObject("data");
      if (m instanceof Creeper) {
        data.addProperty("swell_dir", ((Creeper)m).getSwellDir());
        data.addProperty("swell", MobAiOracle.field(Creeper.class, "swell").getInt(m));
      }
      if (m instanceof Illusioner || hardness == Difficulty.HARD) {
        var blind = m.getEffect(MobEffects.BLINDNESS);
        data.addProperty("blinded", blind == null ? -1 : blind.getDuration());
        data.addProperty("invisible", m.hasEffect(MobEffects.INVISIBILITY));
      }
    }

    void scene(JsonObject out) {
      super.scene(out);
      if (hardness != null) out.addProperty("difficulty", hardness.name().toLowerCase());
      if (claims != null) out.add("claims", claims);
      if (voyage != null) {
        var o = new JsonObject(); o.addProperty("drive", voyage.drive); o.add("from", MobAiOracle.bits(voyage.from));
        o.add("step", MobAiOracle.bits(voyage.step)); o.addProperty("until", voyage.until);
        o.addProperty("width", vessel.getBbWidth()); o.addProperty("height", vessel.getBbHeight());
        out.add("voyage", o);
      }
      hardness = null; village = false; claims = null; voyage = null; vessel = null;
    }
  }

  static MobAiOracle.Spawn spawn(String type, double x, double y, double z, long seed, Map<String, Object> data) {
    return new MobAiOracle.Spawn("minecraft:" + type, new Vec3(x, y, z), 0, seed, data);
  }

  static JsonObject cases(Scene level) throws Exception {
    var stone = Blocks.STONE.defaultBlockState();
    var cases = new JsonArray();
    var none = List.<MobAiOracle.Hit>of();
    var floor = MobAiOracle.floor(63, 24, stone);
    var bow = Map.<String, Object>of("mainhand", "minecraft:bow");
    // An illusioner and a player: it turns invisible, blinds the player (the
    // difficulty is hard) and shoots.
    level.hardness = Difficulty.HARD;
    cases.add(MobAiOracle.run(level, "illusioner_player", floor, List.of(spawn("illusioner", .5, 64, .5, 1009L, bow)),
        List.of(new MobAiOracle.Stand(new Vec3(8.5, 64, 6.5), "survival", null)), none, 700));
    // On normal nothing is blinded.
    cases.add(MobAiOracle.run(level, "illusioner_normal", floor, List.of(spawn("illusioner", .5, 64, .5, 1013L, bow)),
        List.of(new MobAiOracle.Stand(new Vec3(-9.5, 64, 3.5), "survival", null)), none, 400));
    // Two golems, one after the other: each new target is blinded once.
    level.hardness = Difficulty.HARD;
    cases.add(MobAiOracle.run(level, "illusioner_golem", floor,
        List.of(spawn("illusioner", .5, 64, .5, 1019L, bow), spawn("iron_golem", 9.5, 64, .5, 1021L, Map.of("no_ai", true))),
        List.of(), none, 500));
    // Zombies among a village's beds by night, and one shut in by a door.
    var village = new ArrayList<>(MobAiOracle.floor(63, 40, stone));
    for (int[] b : new int[][] {{12, 8}, {-14, 10}, {6, -18}, {-20, -6}, {20, -4}, {-6, 24}}) {
      village.add(new MobAiOracle.Block(b[0], 64, b[1], Blocks.BED.red().defaultBlockState().setValue(BedBlock.PART,
          net.minecraft.world.level.block.state.properties.BedPart.HEAD)));
      village.add(new MobAiOracle.Block(b[0], 64, b[1] + 1, Blocks.BED.red().defaultBlockState()));
    }
    level.village = true;
    cases.add(MobAiOracle.run(level, "zombie_village", village,
        List.of(spawn("zombie", .5, 64, .5, 1031L, Map.of()), spawn("husk", -8.5, 64, -8.5, 1033L, Map.of()),
            spawn("zombie_villager", 15.5, 64, -14.5, 1039L, Map.of())), List.of(), none, 900));
    var house = new ArrayList<>(village);
    for (int x = -3; x <= 3; x++) for (int z = -3; z <= 3; z++) for (int y = 64; y <= 66; y++)
      if ((Math.abs(x) == 3 || Math.abs(z) == 3) && !(x == 3 && z == 0 && y < 66)) house.add(new MobAiOracle.Block(x, y, z, stone));
    var door = Blocks.OAK_DOOR.defaultBlockState().setValue(DoorBlock.FACING, net.minecraft.core.Direction.EAST);
    house.add(new MobAiOracle.Block(3, 64, 0, door));
    house.add(new MobAiOracle.Block(3, 65, 0, door.setValue(DoorBlock.HALF, DoubleBlockHalf.UPPER)));
    level.village = true;
    cases.add(MobAiOracle.run(level, "zombie_village_door", house, List.of(spawn("zombie", .5, 64, .5, 1049L, Map.of())), List.of(), none, 500));
    // Dolphins after a player's boat and nautilus, which then stop.
    var sea = new ArrayList<>(MobAiOracle.box(-12, 48, -10, 60, 48, 10, stone));
    sea.addAll(MobAiOracle.box(-12, 49, -10, 60, 62, 10, Blocks.WATER.defaultBlockState()));
    var helm = List.of(new MobAiOracle.Stand(new Vec3(3.5, 62.8, .5), "survival", null, null, -90, 0));
    level.voyage = new Voyage("minecraft:oak_boat", new Vec3(3.5, 62.6, .5), new Vec3(.15, 0, 0), 260);
    cases.add(MobAiOracle.run(level, "dolphin_boat", sea,
        List.of(spawn("dolphin", .5, 58, 1.5, 1051L, Map.of()), spawn("dolphin", 1.5, 59, -2.5, 1061L, Map.of())), helm, none, 330));
    level.voyage = new Voyage("minecraft:nautilus", new Vec3(3.5, 56, .5), new Vec3(.2, 0, 0), 200);
    cases.add(MobAiOracle.run(level, "dolphin_nautilus", sea, List.of(spawn("dolphin", .5, 58, 1.5, 1063L, Map.of())),
        List.of(new MobAiOracle.Stand(new Vec3(3.5, 56.2, .5), "survival", null, null, -90, 0)), none, 260));
    // Creepers falling: the fuse of a long fall stops short of its end.
    cases.add(MobAiOracle.run(level, "creeper_fall", floor,
        List.of(spawn("creeper", .5, 71.5, .5, 1069L, Map.of()), spawn("creeper", 8.5, 82, .5, 1087L, Map.of()),
            spawn("creeper", -8.5, 66, .5, 1091L, Map.of())), List.of(), none, 120));
    // Mobs without AI struck: the push stays with them, whole.
    cases.add(MobAiOracle.run(level, "no_ai_push", floor,
        List.of(spawn("zombie", .5, 64, .5, 1093L, Map.of("no_ai", true)), spawn("cow", 6.5, 64, .5, 1097L, Map.of("no_ai", true)),
            spawn("sheep", -6.5, 64, .5, 1103L, Map.of("no_ai", true)), spawn("cod", -6.5, 64, 8.5, 1109L, Map.of("no_ai", true))),
        List.of(new MobAiOracle.Stand(new Vec3(2.5, 64, 3.5), "survival", null)),
        List.of(new MobAiOracle.Hit(5, 0, 0, 1.0F), new MobAiOracle.Hit(7, 0, 1, 1.0F), new MobAiOracle.Hit(9, 0, 2, 1.0F),
            new MobAiOracle.Hit(11, 0, 3, 1.0F), new MobAiOracle.Hit(30, 0, 0, 1.0F)), 160));
    var out = new JsonObject(); out.addProperty("version", "26.3");
    out.addProperty("server_sha1", "33680f5f2ac32864d6d7cf5e56a705fdb3e05f4c"); out.add("cases", cases);
    return out;
  }

  public static void main(String[] args) throws Exception {
    if (!args[0].equals("cases")) throw new IllegalArgumentException("usage: HabitOracle cases OUT.json");
    var out = cases(MobAiOracle.setup(Scene.class));
    Files.writeString(Path.of(args[1]), new GsonBuilder().disableHtmlEscaping().serializeNulls().create().toJson(out));
    System.out.println("PASS: " + out.getAsJsonArray("cases").size() + " vanilla traces of mobs' small habits.");
  }
}
