import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.*;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.nbt.*;
import net.minecraft.stats.Stat;
import net.minecraft.util.ProblemReporter;
import net.minecraft.world.InteractionHand;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.item.ItemEntity;
import net.minecraft.world.item.*;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.block.VaultBlock;
import net.minecraft.world.level.block.entity.*;
import net.minecraft.world.level.block.entity.vault.*;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.levelgen.LegacyRandomSource;
import net.minecraft.world.level.storage.TagValueInput;
import net.minecraft.world.phys.*;

/**
 * Vanilla's vaults (VMC-034v), in `TrialSpawnerOracle`'s scene.
 *
 * `facts OUT`: the default configuration, as a vault saves it with every field written out.
 *
 * `cases OUT`: a real `VaultBlockEntity` ticked by its block's ticker, with players that come, go and
 * use items on it by a script. Per tick the trace keeps what each use did (its answer, how many are
 * left, the statistics), what the vault did in order (blocks, level events, sounds, updates, thrown
 * items), the random after it and, where it changed, the block entity as saved and as sent.
 */
public class VaultOracle {
  static class Guest extends TrialSpawnerOracle.Hero {
    float luck; ItemStack hand = ItemStack.EMPTY; VaultProbe vaults;
    public float getLuck() { return luck; }
    public boolean hasInfiniteMaterials() { return creative; }
    public void awardStat(Stat<?> stat, int n) { vaults.note("stat", stat.getName(), n); }
    public ItemStack getItemInHand(InteractionHand h) { return h == InteractionHand.MAIN_HAND ? hand : ItemStack.EMPTY; }
  }

  static class VaultProbe extends TrialSpawnerOracle.TrialProbe {
    VaultBlockEntity vault;
    public BlockEntity getBlockEntity(BlockPos p) { return p.equals(at) ? vault : null; }
    public boolean setBlockAndUpdate(BlockPos p, BlockState s) {
      if (!p.equals(at)) throw new IllegalStateException("a block at " + p);
      if (s == block) return false;
      block = s;
      vault.setBlockState(s);
      note("block", s.getValue(VaultBlock.STATE).getSerializedName(), s.getValue(VaultBlock.OMINOUS));
      return true;
    }
    public boolean addFreshEntity(Entity e) {
      var i = (ItemEntity) e;
      var v = i.getDeltaMovement();
      note("item", i.getX(), i.getY(), i.getZ(), v.x, v.y, v.z, TrialSpawnerOracle.item(i.getItem()));
      return true;
    }
  }

  interface Script { void before(int tick, Run run) throws Exception; }

  static class Run {
    VaultProbe level; JsonArray uses;
    Guest guest(int i) { return (Guest) level.heroes.get(i); }
    /** The player uses `stack` on the vault. */
    void use(int i, ItemStack stack) {
      var g = guest(i);
      g.hand = stack;
      var u = new JsonObject();
      u.addProperty("hero", g.getUUID().toString());
      u.add("item", stack.isEmpty() ? JsonNull.INSTANCE : TrialSpawnerOracle.item(stack));
      u.addProperty("luck", g.luck);
      var before = level.actions;
      level.actions = new JsonArray();
      var hit = new BlockHitResult(Vec3.atCenterOf(level.at), Direction.NORTH, level.at, false);
      var answer = level.block.useItemOn(stack, level, g, InteractionHand.MAIN_HAND, hit);
      u.addProperty("answer", answer.consumesAction());
      u.addProperty("left", stack.getCount());
      u.add("actions", level.actions);
      level.actions = before;
      uses.add(u);
    }
  }

  static class Case {
    final String name, nbt; final long seed; final int ticks; Script script = (t, r) -> {}; long clock = 4990;
    String state = "inactive"; boolean ominous; List<double[]> players = new ArrayList<>();
    Case(String name, long seed, int ticks, String nbt) { this.name = name; this.seed = seed; this.ticks = ticks; this.nbt = nbt; }
    Case player(double x, double y, double z) { players.add(new double[] {x, y, z}); return this; }
    Case script(Script s) { script = s; return this; }
  }

  static CompoundTag parse(String snbt) throws Exception { return TagParser.parseCompoundFully(snbt); }

  static JsonObject run(Case c) throws Exception {
    var scene = new NaturalSpawnOracle.Scene(c.name, "minecraft:overworld", "minecraft:plains");
    var level = NaturalSpawnOracle.probe(scene, VaultProbe.class);
    var u = NaturalSpawnOracle.unsafe;
    var run = new Run(); run.level = level;
    level.heroes = new ArrayList<>(); level.mobs = new ArrayList<>(); level.actions = new JsonArray();
    level.at = new BlockPos(0, 65, 0); level.clock = c.clock;
    var server = (TrialSpawnerOracle.Server) u.allocateInstance(TrialSpawnerOracle.Server.class);
    server.sequences = new HashMap<>(); server.starts = new JsonObject(); server.seed = c.seed;
    level.host = server;
    level.finalizeRandom = new LegacyRandomSource(c.seed);
    for (int i = 0; i < c.players.size(); i++) {
      var p = c.players.get(i);
      var g = (Guest) u.allocateInstance(Guest.class);
      g.index = i; g.held = new HashMap<>(); g.probe = level; g.vaults = level; g.hand = ItemStack.EMPTY;
      g.at(p[0], p[1], p[2]);
      NaturalSpawnOracle.setFinal(Entity.class, "type", g, EntityTypes.PLAYER);
      NaturalSpawnOracle.setFinal(Entity.class, "level", g, level);
      NaturalSpawnOracle.field(Entity.class, "dimensions").set(g, EntityTypes.PLAYER.getDimensions());
      NaturalSpawnOracle.field(Entity.class, "eyeHeight").setFloat(g, EntityTypes.PLAYER.getDimensions().eyeHeight());
      var uuid = uuid(i);
      NaturalSpawnOracle.setFinal(Entity.class, "uuid", g, uuid);
      NaturalSpawnOracle.setFinal(Entity.class, "stringUUID", g, uuid.toString());
      level.heroes.add(g);
    }
    level.block = Blocks.VAULT.defaultBlockState().setValue(VaultBlock.OMINOUS, c.ominous).setValue(VaultBlock.STATE,
        Arrays.stream(VaultState.values()).filter(s -> s.getSerializedName().equals(c.state)).findFirst().orElseThrow());
    var vault = ((VaultBlock) Blocks.VAULT).newBlockEntity(level.at, level.block);
    level.vault = (VaultBlockEntity) vault;
    vault.loadWithComponents(TagValueInput.create(ProblemReporter.DISCARDING, NaturalSpawnOracle.registries, parse(c.nbt)));
    vault.setLevel(level);

    var ticks = new JsonArray();
    CompoundTag saved = null, sent = null;
    String players = null;
    for (int t = 0; t < c.ticks; t++) {
      level.clock++;
      run.uses = new JsonArray();
      c.script.before(t, run);
      level.actions = new JsonArray();
      var row = new JsonObject();
      var list = new JsonArray();
      for (var h : level.heroes) if (!h.away) {
        var a = new JsonArray();
        a.add(h.getUUID().toString()); a.add(h.getX()); a.add(h.getY()); a.add(h.getZ()); a.add(h.creative); a.add(h.spectator);
        list.add(a);
      }
      if (!list.toString().equals(players)) { players = list.toString(); row.add("players", list); }
      if (!run.uses.isEmpty()) row.add("uses", run.uses);
      tick(level, vault);
      if (!level.actions.isEmpty()) row.add("actions", level.actions);
      row.addProperty("random", Long.toString(level.state()));
      var now = vault.saveCustomOnly(NaturalSpawnOracle.registries);
      if (!now.equals(saved)) { saved = now; row.addProperty("saved", now.toString()); }
      var tag = vault.getUpdateTag(NaturalSpawnOracle.registries);
      if (!tag.equals(sent)) { sent = tag; row.addProperty("sent", tag.toString()); }
      ticks.add(row);
    }
    var o = new JsonObject();
    o.addProperty("name", c.name); o.addProperty("nbt", c.nbt); o.addProperty("state", c.state); o.addProperty("ominous", c.ominous);
    o.addProperty("clock", c.clock);
    o.addProperty("random", Long.toString(NaturalSpawnOracle.seedOf(new LegacyRandomSource(c.seed))));
    o.add("sequences", server.starts);
    o.add("ticks", ticks);
    return o;
  }

  @SuppressWarnings("unchecked")
  static <T extends BlockEntity> void tick(VaultProbe level, T vault) {
    var ticker = (BlockEntityTicker<T>) level.block.getTicker(level, vault.getType());
    ticker.tick(level, level.at, level.block, vault);
  }

  static UUID uuid(int i) { return new UUID(0x7000_0000_0000_0000L + i * 977L, (i + 1) * 7919L); }

  static final String OMINOUS = "{config:{loot_table:\"minecraft:chests/trial_chambers/reward_ominous\",key_item:{id:\"minecraft:ominous_trial_key\",count:1}}}";

  static ItemStack key(int n) { return new ItemStack(Items.TRIAL_KEY, n); }

  static List<Case> all() {
    var cases = new ArrayList<Case>();

    // One comes near, tries the wrong things, opens it, stays, and is refused.
    cases.add(new Case("one player", 11, 900, "{}").player(9.5, 65, 0.5).script((t, r) -> {
      if (t == 10) r.use(0, key(1));
      if (t == 45) r.guest(0).at(3.5, 65, 0.5);
      if (t == 100) r.use(0, new ItemStack(Items.OMINOUS_TRIAL_KEY));
      if (t == 105 || t == 114 || t == 115) r.use(0, new ItemStack(Items.STICK, 4));
      if (t == 116) r.use(0, ItemStack.EMPTY);
      if (t == 160) { r.use(0, key(3)); r.use(0, key(2)); }
      if (t == 170) r.use(0, key(2));
      if (t == 600) r.guest(0).at(20.5, 65, 0.5);
      if (t == 640) r.guest(0).at(-2.5, 64, 1.5);
      if (t == 700) r.use(0, key(1));
    }));

    // A creative and a lucky player take turns while a spectator hovers; the first leaves at once.
    var ominous = new Case("ominous", 23, 1500, OMINOUS).player(2.5, 65, 0.5).player(-1.5, 65, 2.5).player(0.5, 66, 0.5).player(1.5, 65, -1.5);
    ominous.ominous = true;
    cases.add(ominous.script((t, r) -> {
      if (t == 0) { r.guest(0).creative = true; r.guest(1).luck = 2.5f; r.guest(2).spectator = true; r.guest(3).away = true; }
      if (t == 60) r.use(0, new ItemStack(Items.OMINOUS_TRIAL_KEY));
      if (t == 61) r.guest(0).away = true;
      if (t == 600) r.use(1, new ItemStack(Items.OMINOUS_TRIAL_KEY, 2));
      if (t == 1000) { r.guest(3).away = false; r.guest(1).at(3.5, 65, 0.5); }
      if (t == 1100) { r.use(1, new ItemStack(Items.OMINOUS_TRIAL_KEY)); }
      if (t == 1101) r.use(3, new ItemStack(Items.OMINOUS_TRIAL_KEY));
    }));

    // Its edges: a block it wakes at, one it stays awake at, one it does not.
    cases.add(new Case("edges", 31, 400, "{}").player(4.5, 65, 0.5).script((t, r) -> {
      if (t == 60) r.guest(0).at(3.5, 65, 0.5);
      if (t == 120) r.guest(0).at(4.5, 65, 0.5);
      if (t == 160) r.guest(0).at(4.5, 65, 2.5);
      if (t == 200) r.guest(0).at(4.5, 65, 3.5);
      if (t == 240) r.guest(0).at(4.5, 65, 0.5);
      if (t == 300) r.guest(0).at(2.5, 67, 2.5);
    }));

    // Everything of its own: four keys that carry a name, another table to show, wide ranges.
    cases.add(new Case("own", 47, 700, "{config:{loot_table:\"minecraft:chests/simple_dungeon\",activation_range:7.5d,deactivation_range:9.0d,"
        + "key_item:{id:\"minecraft:gold_nugget\",count:4,components:{\"minecraft:custom_name\":\"Token\"}},override_loot_table_to_display:\"minecraft:chests/trial_chambers/reward_ominous_unique\"},"
        + "shared_data:{connected_particles_range:9.0d}}").player(7.5, 65, 0.5).script((t, r) -> {
      var token = new ItemStack(Items.GOLD_NUGGET, 6);
      if (t == 50) r.use(0, token.copy());
      token.set(net.minecraft.core.component.DataComponents.CUSTOM_NAME, net.minecraft.network.chat.Component.literal("Token"));
      if (t == 70) r.use(0, token.copyWithCount(3));
      if (t == 100) r.use(0, token.copy());
      if (t == 101) r.guest(0).at(30.5, 65, 0.5);
    }));

    // A configuration that names no key opens for nobody and shows nothing.
    cases.add(new Case("no key", 53, 200, "{config:{activation_range:3.0d}}").player(1.5, 65, 0.5).script((t, r) -> {
      if (t == 60) r.use(0, key(1));
    }));

    // One whose ranges cross is no configuration; a table there is not gives nothing and takes nothing.
    cases.add(new Case("crossed", 59, 200, "{config:{activation_range:6.0d,deactivation_range:2.0d,loot_table:\"minecraft:chests/simple_dungeon\"}}").player(3.5, 65, 0.5));
    cases.add(new Case("no table", 61, 200, "{config:{loot_table:\"minecraft:none\",key_item:{id:\"minecraft:trial_key\",count:1}}}").player(3.5, 65, 0.5).script((t, r) -> {
      if (t == 60) r.use(0, key(1));
    }));

    // 128 were paid; one more drops the first, who may come again.
    var ids = new StringJoiner(",", "[", "]");
    ids.add(ints(uuid(1)));
    for (int i = 0; i < 127; i++) ids.add("[I;9," + i + ",0,1]");
    cases.add(new Case("many", 67, 1400, "{config:{key_item:{id:\"minecraft:trial_key\",count:1}},server_data:{rewarded_players:" + ids + "}}")
        .player(2.5, 65, 0.5).player(-2.5, 65, 0.5).script((t, r) -> {
      if (t == 50) { r.use(1, key(1)); r.use(0, key(1)); }
      if (t == 700) r.use(1, key(1));
    }));

    // Saved while it paid, nobody there; and while it was unlocked.
    var paying = new Case("saved ejecting", 71, 200, "{config:{key_item:{id:\"minecraft:trial_key\",count:1}},server_data:{state_updating_resumes_at:5010L,"
        + "items_to_eject:[{id:\"minecraft:emerald\",count:3},{id:\"minecraft:arrow\",count:5},{id:\"minecraft:iron_axe\",count:1,components:{\"minecraft:damage\":20}}]},"
        + "shared_data:{display_item:{id:\"minecraft:arrow\",count:5}}}");
    paying.state = "ejecting";
    cases.add(paying);
    var unlocked = new Case("saved unlocking", 73, 200, "{config:{key_item:{id:\"minecraft:trial_key\",count:1}},server_data:{state_updating_resumes_at:4996L,"
        + "rewarded_players:[" + ints(uuid(0)) + "],items_to_eject:[{id:\"minecraft:emerald\",count:3}]},shared_data:{display_item:{id:\"minecraft:emerald\",count:3},connected_players:[" + ints(uuid(0)) + "]}}")
        .player(1.5, 65, 0.5);
    unlocked.state = "unlocking";
    cases.add(unlocked);
    return cases;
  }

  static String ints(UUID id) {
    var a = UUIDUtil.uuidToIntArray(id);
    return "[I;" + a[0] + "," + a[1] + "," + a[2] + "," + a[3] + "]";
  }

  static void cases(Path out) throws Exception {
    var rows = new JsonArray();
    for (var c : all()) {
      var row = run(c);
      var kinds = new TreeMap<String, Integer>();
      for (var t : row.getAsJsonArray("ticks")) {
        var list = t.getAsJsonObject().getAsJsonArray("actions");
        if (list != null) for (var a : list) kinds.merge(a.getAsJsonArray().get(0).getAsString(), 1, Integer::sum);
      }
      System.out.println(c.name + ": " + kinds);
      rows.add(row);
    }
    var root = new JsonObject();
    root.addProperty("version", Pin.VERSION);
    root.add("cases", rows);
    Files.writeString(out, new Gson().toJson(root));
    System.out.println("PASS: " + rows.size() + " vaults");
  }

  static void facts(Path out) throws Exception {
    var c = VaultConfig.DEFAULT;
    var o = new JsonObject();
    o.addProperty("version", Pin.VERSION);
    o.addProperty("loot_table", c.lootTable().identifier().toString());
    o.addProperty("activation_range", c.activationRange());
    o.addProperty("deactivation_range", c.deactivationRange());
    o.add("key_item", TrialSpawnerOracle.item(c.keyItem()));
    var most = VaultServerData.class.getDeclaredField("MAX_REWARD_PLAYERS");
    most.setAccessible(true);
    o.addProperty("rewarded_players", most.getInt(null));
    Files.writeString(out, new GsonBuilder().setPrettyPrinting().disableHtmlEscaping().create().toJson(o) + "\n");
    System.out.println("PASS: a vault's defaults");
  }

  public static void main(String[] args) throws Exception {
    TrialSpawnerOracle.load();
    switch (args[0]) {
      case "facts" -> facts(Path.of(args[1]));
      case "cases" -> cases(Path.of(args[1]));
      default -> throw new IllegalArgumentException(args[0]);
    }
  }
}
