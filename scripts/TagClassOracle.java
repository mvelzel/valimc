import com.google.gson.*;
import java.lang.reflect.Modifier;
import java.nio.file.*;
import java.util.*;
import java.util.concurrent.*;
import java.util.function.Supplier;
import net.minecraft.core.Direction;
import net.minecraft.core.Holder;
import net.minecraft.core.RegistryAccess;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.core.registries.Registries;
import net.minecraft.tags.FluidTags;
import net.minecraft.tags.TagKey;
import net.minecraft.world.item.BlockItem;
import net.minecraft.world.item.ItemStack;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.material.Fluid;
import net.minecraft.world.level.material.FluidState;

/**
 * What block tags decide in the tables of support, placement and shape updates (VMC-008b3).
 *
 * `SupportOracle`, `ShapeOracle` and `PlacementOracle` sort all states into classes by what a rule
 * makes of them in a cell, under vanilla's tags. This oracle runs the same rules of vanilla over
 * the finished tables with ghosts: a state that says the opposite of some tags. Per row and cell
 * it finds the tags the rule asks of the cell, and for each membership of them (bit i: in the ith
 * tag) which state of vanilla's stands in for every state: one the rule treats the same in scenes
 * that tell all classes of the cell apart, and in some more. The table then needs no new class for
 * the tags of a data pack, only other states' classes. A row where no state stands in, or that
 * asks its own state for a tag, fails the run.
 *
 * `TagClassOracle CASES.json cases`, on a server whose tags are a pack's (`TagPack run`), writes
 * what vanilla answers there in scenes with the states the pack put in a tag or took out.
 *
 * Usage: TagClassOracle OUT.json, for `priv/physics/tag_classes.json`: `donors` (runs of
 * `[first state, stand-in]`, by state) and per table its cells: `offset`, `tags`, `donors` by
 * membership, and the rows they are of: `states` (runs), with a `direction` in the shape table, or
 * `items`.
 */
public class TagClassOracle {
  static BlockState[] STATES;
  static int COUNT;
  static sun.misc.Unsafe UNSAFE;

  // ---- Ghosts ----

  /** A block state that says the opposite of some tags, or notes the tags it is asked for. */
  static final class Ghost extends BlockState {
    BlockState plain;
    List<TagKey<?>> flipped;
    Set<TagKey<?>> asked;
    boolean self;

    private Ghost() { super(null, null, null); }

    // Blocks look their shapes up by state, so a neighbour's own rules get its plain state.
    @Override protected BlockState asState() { return self ? this : plain; }

    @Override public boolean is(TagKey<Block> tag) {
      if (asked != null) asked.add(tag);
      return plain.is(tag) != flipped.contains(tag);
    }
  }

  /** A fluid's holder that says the opposite of some tags, or notes the tags it is asked for. */
  static final class GhostHolder extends Holder.Reference<Fluid> {
    Holder<Fluid> plain;
    List<TagKey<?>> flipped;
    Set<TagKey<?>> asked;

    private GhostHolder() { super(null, null, null, null); }

    @Override public boolean is(TagKey<Fluid> tag) {
      // What is water or lava the game itself keeps (the ticket's differences).
      if (asked != null && tag != FluidTags.WATER && tag != FluidTags.LAVA) asked.add(tag);
      return plain.is(tag) != flipped.contains(tag);
    }
  }

  static long offset(Class<?> k, Class<?> type) {
    var found = Arrays.stream(k.getDeclaredFields()).filter(f -> !Modifier.isStatic(f.getModifiers()) && f.getType() == type).toList();
    if (found.size() != 1) throw new AssertionError(k + " has " + found.size() + " fields of " + type);
    return UNSAFE.objectFieldOffset(found.get(0));
  }

  /** A copy of `from`, field by field; a class that keeps nothing but what `k` and up declare. */
  static <T> T copy(T from, Class<?> k) {
    try {
      var to = UNSAFE.allocateInstance(from.getClass());
      for (; k != Object.class; k = k.getSuperclass()) for (var f : k.getDeclaredFields()) {
        if (Modifier.isStatic(f.getModifiers())) continue;
        long o = UNSAFE.objectFieldOffset(f);
        var type = f.getType();
        if (!type.isPrimitive()) UNSAFE.putObject(to, o, UNSAFE.getObject(from, o));
        else if (type == boolean.class) UNSAFE.putBoolean(to, o, UNSAFE.getBoolean(from, o));
        else if (type == int.class) UNSAFE.putInt(to, o, UNSAFE.getInt(from, o));
        else if (type == float.class) UNSAFE.putFloat(to, o, UNSAFE.getFloat(from, o));
        else throw new AssertionError("A field of another kind: " + f);
      }
      @SuppressWarnings("unchecked") var out = (T) to;
      return out;
    } catch (InstantiationException e) {
      throw new AssertionError(e);
    }
  }

  /** The blocks whose rules ask the fluid of a cell for a tag, besides for being water or lava. */
  static final Set<String> FLUID_ASKERS = Set.of("frogspawn", "lily_pad", "sugar_cane");

  /** `fluid` with a type of its own, for rules that ask its tags and nothing else of its type. */
  static FluidState ghost(FluidState fluid, List<TagKey<?>> flipped, Set<TagKey<?>> asked) {
    try {
      var holder = (GhostHolder) UNSAFE.allocateInstance(GhostHolder.class);
      for (var f : Holder.Reference.class.getDeclaredFields()) {
        long o = UNSAFE.objectFieldOffset(f);
        UNSAFE.putObject(holder, o, UNSAFE.getObject(fluid.typeHolder(), o));
      }
      holder.plain = fluid.typeHolder();
      holder.flipped = flipped;
      holder.asked = asked;
      var type = copy(fluid.getType(), fluid.getType().getClass());
      UNSAFE.putObject(type, offset(Fluid.class, Holder.Reference.class), holder);
      var out = copy(fluid, FluidState.class);
      UNSAFE.putObject(out, UNSAFE.objectFieldOffset(net.minecraft.world.level.block.state.StateHolder.class.getDeclaredField("owner")), type);
      return out;
    } catch (ReflectiveOperationException e) {
      throw new AssertionError(e);
    }
  }

  /** Whether `state` is in `tag`, a block's or its fluid's. */
  @SuppressWarnings("unchecked")
  static boolean in(BlockState state, TagKey<?> tag) {
    return tag.registry() == (Object) Registries.FLUID ? state.getFluidState().is((TagKey<Fluid>) tag) : state.is((TagKey<Block>) tag);
  }

  /** The offsets of a state's fields by their kind: objects, ints, booleans, floats. */
  static final List<List<Long>> FIELDS = List.of(new ArrayList<>(), new ArrayList<>(), new ArrayList<>(), new ArrayList<>());

  static long FLUID_STATE;

  static void fields() {
    FLUID_STATE = offset(net.minecraft.world.level.block.state.BlockBehaviour.BlockStateBase.class, FluidState.class);
    for (Class<?> k = BlockState.class; k != Object.class; k = k.getSuperclass()) for (var f : k.getDeclaredFields()) {
      if (Modifier.isStatic(f.getModifiers())) continue;
      var type = f.getType();
      int kind = !type.isPrimitive() ? 0 : List.of(int.class, boolean.class, float.class).indexOf(type) + 1;
      if (kind == 0 && type.isPrimitive()) throw new AssertionError("A state's field of another kind: " + f);
      FIELDS.get(kind).add(UNSAFE.objectFieldOffset(f));
    }
  }

  static Ghost ghost(Row row, BlockState plain, List<TagKey<?>> flipped, Set<TagKey<?>> asked) {
    try {
      var g = (Ghost) UNSAFE.allocateInstance(Ghost.class);
      for (long f : FIELDS.get(0)) UNSAFE.putObject(g, f, UNSAFE.getObject(plain, f));
      for (long f : FIELDS.get(1)) UNSAFE.putInt(g, f, UNSAFE.getInt(plain, f));
      for (long f : FIELDS.get(2)) UNSAFE.putBoolean(g, f, UNSAFE.getBoolean(plain, f));
      for (long f : FIELDS.get(3)) UNSAFE.putFloat(g, f, UNSAFE.getFloat(plain, f));
      g.plain = plain;
      g.flipped = flipped;
      g.asked = asked;
      if (FLUID_ASKERS.contains(name(row.block()))) UNSAFE.putObject(g, FLUID_STATE, ghost(plain.getFluidState(), flipped, asked));
      return g;
    } catch (InstantiationException e) {
      throw new AssertionError(e);
    }
  }

  // ---- The analysis of a row ----

  /** A row of a table: the cells it reads with their classes, and vanilla's answer for them. */
  abstract static class Row {
    final String who;
    final int[][] offsets, classes;
    Row(String who, int[][] offsets, int[][] classes) { this.who = who; this.offsets = offsets; this.classes = classes; }
    /** What the answer depends on besides the cells. */
    abstract Object inputs(Random random);
    abstract long[] answer(BlockState[] cells, Object inputs);
    /** The block the row is of. */
    abstract Block block();
    /** An answer as a case has it, before its cells. */
    abstract JsonArray line(long[] answer, Object inputs);
  }

  /** What has no stand-in and why, by the row. */
  static final TreeMap<String, Integer> LEFT = new TreeMap<>();
  static void left(String what) { synchronized (LEFT) { LEFT.merge(what, 1, Integer::sum); } }

  /** What a cell asks, and per membership the stand-in of every state. */
  record Cell(int[] offset, List<TagKey<?>> tags, List<int[]> donors) {}

  /** A cell's surroundings: the states of the others and the inputs. */
  record Scene(BlockState[] cells, Object inputs) {}

  static final int SAMPLES = 4096, MORE = 12, CHECKS = 400;

  static BlockState[] reps(int[] classes) {
    var out = new BlockState[Arrays.stream(classes).max().getAsInt() + 1];
    for (int n = COUNT - 1; n >= 0; n--) out[classes[n]] = STATES[n];
    return out;
  }

  static List<Long> answers(Row row, int at, List<Scene> scenes, BlockState state) {
    var out = new ArrayList<Long>();
    for (var scene : scenes) {
      scene.cells[at] = state;
      for (long answer : row.answer(scene.cells, scene.inputs)) out.add(answer);
    }
    return out;
  }

  static List<Cell> analyze(Row row) {
    var random = new Random(row.who.hashCode());
    int size = row.offsets.length;
    var reps = Arrays.stream(row.classes).map(TagClassOracle::reps).toArray(BlockState[][]::new);
    var asked = new ArrayList<Set<TagKey<?>>>();
    for (int i = 0; i < size; i++) asked.add(new HashSet<>());
    for (int k = 0; k < CHECKS; k++) {
      var cells = new BlockState[size];
      for (int i = 0; i < size; i++) cells[i] = ghost(row, random.nextInt(4) == 0 ? STATES[random.nextInt(COUNT)] : reps[i][random.nextInt(reps[i].length)], List.of(), asked.get(i));
      row.answer(cells, row.inputs(random));
    }
    var out = new ArrayList<Cell>();
    if (asked.stream().allMatch(Set::isEmpty)) return out;
    // A table can be wrong for vanilla's own tags already: the shape table's stem of a big dripleaf,
    // which needs both neighbours at once, always asks for a tick.
    var wrong = false;
    for (int k = 0; k < CHECKS; k++) {
      var cells = new BlockState[size];
      var own = new BlockState[size];
      for (int i = 0; i < size; i++) {
        cells[i] = random.nextBoolean() ? STATES[random.nextInt(COUNT)] : random.nextBoolean() ? row.block().defaultBlockState() : reps[i][random.nextInt(reps[i].length)];
        own[i] = reps[i][row.classes[i][Block.getId(cells[i])]];
      }
      var inputs = row.inputs(random);
      if (!Arrays.equals(row.answer(cells, inputs), row.answer(own, inputs))) wrong = true;
    }
    var of = new Cell[size];
    for (int i = 0; i < size; i++) if (!asked.get(i).isEmpty()) out.add(of[i] = cell(row, i, reps, asked.get(i), random));
    if (out.isEmpty()) return out;
    // Every cell at once, any state in any membership: the stand-ins must answer as the ghosts do.
    for (int k = 0; k < CHECKS; k++) {
      var ghosts = new BlockState[size];
      var donors = new BlockState[size];
      for (int i = 0; i < size; i++) {
        var state = random.nextBoolean() ? STATES[random.nextInt(COUNT)] : reps[i][random.nextInt(reps[i].length)];
        ghosts[i] = donors[i] = state;
        if (of[i] == null) continue;
        int member = random.nextInt(of[i].donors.size());
        var flips = flips(state, of[i].tags, member);
        if (flips.isEmpty()) continue;
        donors[i] = STATES[of[i].donors.get(member)[Block.getId(state)]];
        // What has no stand-in keeps its own class.
        if (donors[i] == STATES[of[i].donors.get(own(state, of[i].tags))[Block.getId(state)]]) continue;
        ghosts[i] = ghost(row, state, flips, null);
      }
      var inputs = row.inputs(random);
      if (Arrays.equals(row.answer(ghosts, inputs), row.answer(donors, inputs))) continue;
      if (!wrong) throw new AssertionError(row.who + ": the stand-ins answer otherwise");
      left(name(row.block()) + ": its table is wrong already");
      return List.of();
    }
    return out;
  }

  /** The tags of which `state` has to say the opposite to be a member as `member` tells. */
  static List<TagKey<?>> flips(BlockState state, List<TagKey<?>> tags, int member) {
    var out = new ArrayList<TagKey<?>>();
    for (int t = 0; t < tags.size(); t++) if (in(state, tags.get(t)) != ((member & 1 << t) != 0)) out.add(tags.get(t));
    return out;
  }

  /** The membership `state` has under vanilla's tags. */
  static int own(BlockState state, List<TagKey<?>> tags) {
    int member = 0;
    for (int t = 0; t < tags.size(); t++) if (in(state, tags.get(t))) member |= 1 << t;
    return member;
  }

  static Cell cell(Row row, int at, BlockState[][] reps, Set<TagKey<?>> asked, Random random) {
    List<TagKey<?>> tags = asked.stream().sorted(Comparator.comparing(TagClassOracle::name)).collect(java.util.stream.Collectors.toList());
    if (tags.size() > 3) throw new AssertionError(row.who + ": a cell asks " + tags);
    // Scenes that tell the classes apart, and some more.
    var own = reps[at];
    var scenes = new ArrayList<Scene>();
    int[] groups = new int[own.length];
    int count = 1;
    for (int k = 0, more = 0; k < SAMPLES && (count < own.length || more < MORE); k++) {
      var cells = new BlockState[reps.length];
      for (int i = 0; i < reps.length; i++) cells[i] = reps[i][random.nextInt(reps[i].length)];
      var scene = new Scene(cells, row.inputs(random));
      var ids = new HashMap<List<Long>, Integer>();
      int[] split = new int[own.length];
      for (int c = 0; c < own.length; c++) {
        var key = answers(row, at, List.of(scene), own[c]);
        key.add((long) groups[c]);
        split[c] = number(ids, key);
      }
      if (ids.size() > count) { groups = split; count = ids.size(); scenes.add(scene); }
      else if (more < MORE) { more++; scenes.add(scene); }
    }
    // Of classes that no scene tells apart the first stands for all.
    var byAnswer = new HashMap<List<Long>, Integer>();
    int[] first = new int[own.length];
    for (int c = 0; c < own.length; c++) {
      int id = Block.getId(own[c]);
      var known = byAnswer.putIfAbsent(answers(row, at, scenes, own[c]), id);
      first[c] = known == null ? id : known;
    }
    var donors = new ArrayList<int[]>();
    for (int member = 0; member < 1 << tags.size(); member++) {
      int[] out = new int[COUNT];
      for (int n = 0; n < COUNT; n++) {
        var flips = flips(STATES[n], tags, member);
        Integer donor = first[row.classes[at][n]];
        if (!flips.isEmpty()) {
          var reason = "";
          try {
            var like = byAnswer.get(answers(row, at, scenes, ghost(row, STATES[n], flips, null)));
            if (like != null) donor = like; else reason = "acts like no other state";
          } catch (IllegalArgumentException e) {
            reason = "makes vanilla fail";
          }
          if (!reason.isEmpty()) {
            var what = name(row.block()) + " beside " + name(STATES[n].getBlock()) + " " + reason;
            if (!known(row.block(), STATES[n], reason)) throw new AssertionError(row.who + ": " + what + " with the opposite of " + flips);
            left(name(row.block()).replaceAll("^(waxed_)?(exposed_|weathered_|oxidized_)?copper_chest$", "copper_chest") + ": what it asks a property of, or merges with");
          }
        }
        out[n] = donor;
      }
      donors.add(SupportOracle.intern(out));
    }
    return new Cell(row.offsets[at], tags, donors);
  }

  /**
   * What stays as it is under vanilla's tags, whatever a pack says: a block in a tag whose blocks
   * all have a property, without it (vanilla fails on it); a chest that is not of copper beside one
   * that is (vanilla makes a chest of the other kind of the two); a chorus plant on air.
   */
  static boolean known(Block block, BlockState beside, String reason) {
    return reason.equals("makes vanilla fail") || block instanceof CopperChestBlock && beside.getBlock() instanceof ChestBlock
        || block instanceof ChorusPlantBlock && beside.isAir();
  }

  static <K> int number(Map<K, Integer> ids, K key) {
    var known = ids.putIfAbsent(key, ids.size());
    return known == null ? ids.size() - 1 : known;
  }

  /** Every state's class told apart by any of `partitions`. */
  static int[] joint(List<int[]> partitions) {
    if (partitions.size() == 1) return partitions.get(0);
    var ids = new HashMap<List<Integer>, Integer>();
    int[] out = new int[COUNT];
    for (int n = 0; n < COUNT; n++) { int k = n; out[n] = number(ids, partitions.stream().map(p -> p[k]).toList()); }
    return SupportOracle.intern(out);
  }

  // ---- The tables ----

  static JsonObject read(String file) throws Exception { return JsonParser.parseString(Files.readString(Path.of("priv/" + file))).getAsJsonObject(); }

  static int[] ints(JsonElement list) {
    var a = list.getAsJsonArray();
    int[] out = new int[a.size()];
    for (int i = 0; i < out.length; i++) out[i] = a.get(i).getAsInt();
    return out;
  }

  static int[] partition(JsonElement runs) {
    int[] r = ints(runs), out = new int[COUNT];
    for (int i = 0; i < r.length; i += 2) Arrays.fill(out, r[i], i + 2 < r.length ? r[i + 2] : COUNT, r[i + 1]);
    return SupportOracle.intern(out);
  }

  static List<int[]> partitions(JsonObject table) {
    var out = new ArrayList<int[]>();
    for (var p : table.getAsJsonArray("partitions")) out.add(partition(p));
    return out;
  }

  /** The cells of a row, the classes of all partitions at an offset joined. */
  static final class Reads {
    final TreeMap<Integer, List<int[]>> cells = new TreeMap<>();
    void add(int[] offset, int[] classes) { cells.computeIfAbsent(SupportOracle.index(offset[0], offset[1], offset[2]), k -> new ArrayList<>()).add(classes); }
    int[][] offsets() { return cells.keySet().stream().map(SupportOracle::offset).toArray(int[][]::new); }
    int[][] classes() { return cells.values().stream().map(TagClassOracle::joint).toArray(int[][]::new); }
  }

  /** A tag as its file is called: `block/supports_vegetation`. */
  static String name(TagKey<?> tag) { return tag.registry().identifier().getPath() + "/" + tag.location().getPath(); }

  static String name(Block block) { return BuiltInRegistries.BLOCK.getKey(block).getPath(); }

  static final ThreadLocal<SupportOracle.Probe> SUPPORT = ThreadLocal.withInitial(SupportOracle.Probe::new);
  static final int[] LIGHTS = {0, 7, 8, 11, 12, 13, 15};

  /** A state's survival, and in play what an update from each side does to it. */
  static final class Survival extends Row {
    final BlockState state;
    final boolean play;
    Survival(BlockState state, Reads reads, boolean play) { super(state + (play ? " in play" : " in generation"), reads.offsets(), reads.classes()); this.state = state; this.play = play; }
    Block block() { return state.getBlock(); }
    JsonArray line(long[] answer, Object inputs) {
      var out = SupportOracle.json(new int[] {Block.getId(state), (Integer) inputs, (int) (answer[0] >> 32)});
      for (int d = 1; d < answer.length; d++) out.add(answer[d]);
      return out;
    }
    Object inputs(Random random) { return play ? LIGHTS[random.nextInt(LIGHTS.length)] : -1; }
    long[] answer(BlockState[] cells, Object inputs) {
      var p = SUPPORT.get();
      p.clear();
      p.self = state;
      for (int i = 0; i < cells.length; i++) p.put(SupportOracle.index(offsets[i][0], offsets[i][1], offsets[i][2]), cells[i]);
      p.level15 = (Integer) inputs;
      try {
        long alive = p.survive() ? 1 : 0;
        long[] out = new long[play ? 7 : 1];
        out[0] = alive << 32 | p.trace & 0xffffffffL;
        for (int d = 1; d < out.length; d++) try { out[d] = p.update(SupportOracle.DIRS[d - 1]); } catch (SupportOracle.Unsupported e) { out[d] = -2; }
        return out;
      } finally {
        p.level15 = -1;
      }
    }
  }

  static JsonArray survival(String file, boolean play) throws Exception {
    SupportOracle.WORLDGEN = !play;
    var table = read(file);
    var partitions = partitions(table);
    var rows = new LinkedHashMap<List<Object>, Supplier<Row>>();
    var states = new HashMap<List<Object>, List<Integer>>();
    for (var run : table.getAsJsonArray("states")) {
      int[] r = ints(run);
      for (int n = r[0]; n <= r[1]; n++) {
        var key = List.<Object>of(STATES[n].getBlock(), r[2]);
        states.computeIfAbsent(key, k -> new ArrayList<>()).add(n);
        var state = STATES[n];
        rows.putIfAbsent(key, () -> {
          var reads = new Reads();
          var profile = play ? table.getAsJsonArray("profiles").get(r[2]).getAsJsonObject() : null;
          var rule = play ? profile.get("rule") : new JsonPrimitive(r[2]);
          if (rule != null) {
            var o = table.getAsJsonArray("rules").get(rule.getAsInt()).getAsJsonObject();
            int[] parts = ints(o.get("partitions"));
            for (int i = 0; i < parts.length; i++) reads.add(ints(o.getAsJsonArray("offsets").get(i)), partitions.get(parts[i]));
          }
          if (play) for (var o : profile.getAsJsonArray("overrides")) {
            var d = SupportOracle.DIRS[o.getAsJsonArray().get(0).getAsInt()];
            reads.add(new int[] {d.getStepX(), d.getStepY(), d.getStepZ()}, partitions.get(o.getAsJsonArray().get(1).getAsInt()));
          }
          return new Survival(state, reads, play);
        });
      }
    }
    return gather(file, rows, (cell, key) -> addStates(cell, states.get(key)));
  }

  static final ThreadLocal<ShapeOracle.Probe> SHAPE = ThreadLocal.withInitial(ShapeOracle.Probe::new);

  /** What a state becomes by an update from one side. */
  static final class Shape extends Row {
    final BlockState state;
    final Direction side;
    Shape(BlockState state, Direction side, Reads reads) { super(state + " " + side, reads.offsets(), reads.classes()); this.state = state; this.side = side; }
    Block block() { return state.getBlock(); }
    JsonArray line(long[] answer, Object inputs) {
      var out = SupportOracle.json(new int[] {Block.getId(state), side.ordinal()});
      out.add(ShapeOracle.key(answer[0]));
      return out;
    }
    Object inputs(Random random) { return null; }
    long[] answer(BlockState[] cells, Object inputs) {
      var p = SHAPE.get();
      p.clear();
      for (int i = 0; i < cells.length; i++) p.put(ShapeOracle.index(offsets[i][0], offsets[i][1], offsets[i][2]), cells[i]);
      return new long[] {p.outcome(state, side), p.trace};
    }
  }

  static JsonArray shapes(String file) throws Exception {
    var table = read(file);
    var partitions = partitions(table);
    var rows = new LinkedHashMap<List<Object>, Supplier<Row>>();
    var states = new HashMap<List<Object>, List<Integer>>();
    for (var row : table.getAsJsonArray("states")) {
      int[] r = ints(row);
      for (var side : ShapeOracle.DIRS) {
        int rule = r[1 + side.ordinal()];
        if (rule < 0) continue;
        var key = List.<Object>of(STATES[r[0]].getBlock(), rule, side);
        states.computeIfAbsent(key, k -> new ArrayList<>()).add(r[0]);
        rows.putIfAbsent(key, () -> {
          var o = table.getAsJsonArray("rules").get(rule).getAsJsonObject();
          var reads = new Reads();
          int[] parts = ints(o.get("partitions"));
          for (int i = 0; i < parts.length; i++) reads.add(ints(o.getAsJsonArray("offsets").get(i)), partitions.get(parts[i]));
          return new Shape(STATES[r[0]], side, reads);
        });
      }
    }
    return gather(file, rows, (cell, key) -> {
      cell.addProperty("direction", ((Direction) key.get(2)).ordinal());
      addStates(cell, states.get(key));
    });
  }

  static final ThreadLocal<PlacementOracle.Probe> PLACE = ThreadLocal.withInitial(() -> {
    try {
      var p = new PlacementOracle.Probe();
      PlacementOracle.CURRENT.set(p);
      return p;
    } catch (Exception e) {
      throw new AssertionError(e);
    }
  });

  /** What an item places. */
  static final class Placement extends Row {
    final PlacementOracle.Job job;
    Placement(PlacementOracle.Job job, Reads reads) { super("placing " + job.item(), reads.offsets(), reads.classes()); this.job = job; }
    Block block() { return job.item().getBlock(); }
    JsonArray line(long[] answer, Object inputs) {
      var out = new JsonArray();
      out.add(BuiltInRegistries.ITEM.getId(job.item()));
      out.add(SupportOracle.json((int[]) inputs));
      out.add(PlacementOracle.OUTCOME_KEYS.get((int) answer[0]));
      return out;
    }
    Object inputs(Random random) { return Arrays.stream(PlacementOracle.DOMAIN).map(random::nextInt).toArray(); }
    long[] answer(BlockState[] cells, Object inputs) {
      var p = PLACE.get();
      PlacementOracle.mask(p, job);
      p.clear();
      System.arraycopy((int[]) inputs, 0, p.vars, 0, p.vars.length);
      for (int i = 0; i < cells.length; i++) p.put(PlacementOracle.index(offsets[i][0], offsets[i][1], offsets[i][2]), cells[i]);
      return new long[] {p.outcome(job), p.trace};
    }
  }

  static JsonArray placement(String file) throws Exception {
    var table = read(file);
    var nodes = table.getAsJsonArray("nodes");
    int[] fluids = Arrays.stream(STATES).mapToInt(s -> BuiltInRegistries.FLUID.getId(s.getFluidState().getType())).toArray();
    var partitions = new ArrayList<int[]>();
    for (var p : table.getAsJsonArray("partitions")) {
      int[] coarse = partition(p.getAsJsonObject().get("runs")), classes = new int[COUNT];
      var byFluid = p.getAsJsonObject().getAsJsonArray("fluids");
      for (int n = 0; n < COUNT; n++) classes[n] = byFluid.get(coarse[n]).getAsJsonArray().get(fluids[n]).getAsInt();
      partitions.add(SupportOracle.intern(classes));
    }
    PlacementOracle.UNSAFE = UNSAFE;
    PlacementOracle.REGISTRIES = ShapeOracle.REGISTRIES;
    PlacementOracle.COUNT = COUNT;
    PlacementOracle.STATES = STATES;
    PlacementOracle.AIR = Blocks.AIR.defaultBlockState();
    PlacementOracle.GET_PLACEMENT_STATE = BlockItem.class.getDeclaredMethod("getPlacementState", net.minecraft.world.item.context.BlockPlaceContext.class);
    PlacementOracle.PLACE_BLOCK = BlockItem.class.getDeclaredMethod("placeBlock", net.minecraft.world.item.context.BlockPlaceContext.class, BlockState.class);
    PlacementOracle.GET_PLACEMENT_STATE.setAccessible(true);
    PlacementOracle.PLACE_BLOCK.setAccessible(true);
    PlacementOracle.views(PLACE.get());
    var rows = new LinkedHashMap<List<Object>, Supplier<Row>>();
    for (var entry : table.getAsJsonArray("items")) {
      int[] r = ints(entry);
      rows.put(List.of(r[0]), () -> {
        var reads = new Reads();
        var open = new ArrayDeque<Integer>(List.of(r[1]));
        var seen = new HashSet<Integer>();
        var known = new HashSet<List<Integer>>();
        while (!open.isEmpty()) {
          int at = open.pop();
          if (at < 0 || !seen.add(at)) continue;
          int[] n = ints(nodes.get(at));
          if (n[0] == 1 && known.add(List.of(n[1], n[2], n[3], n[4]))) reads.add(new int[] {n[1], n[2], n[3]}, partitions.get(n[4]));
          for (int i = n[0] == 0 ? 2 : 5; i < n.length; i++) open.push(n[i]);
        }
        var item = (BlockItem) BuiltInRegistries.ITEM.byId(r[0]);
        // As in `PlacementOracle`: what the table leaves to other code.
        var block = item.getBlock();
        var placedBy = !(block instanceof WitherSkullBlock || block instanceof WitherWallSkullBlock || block instanceof TripWireHookBlock
            || block instanceof net.minecraft.world.level.block.piston.PistonBaseBlock || block instanceof DiodeBlock);
        return new Placement(new PlacementOracle.Job(item, new ItemStack(item), r[2], placedBy), reads);
      });
    }
    return gather(file, rows, (cell, key) -> {
      if (!cell.has("items")) cell.add("items", new JsonArray());
      cell.getAsJsonArray("items").add((Integer) key.get(0));
    });
  }

  // ---- Output ----

  static final List<int[]> DONORS = new ArrayList<>();

  static int donor(int[] donors) {
    for (int i = 0; i < DONORS.size(); i++) if (DONORS.get(i) == donors) return i;
    DONORS.add(donors);
    return DONORS.size() - 1;
  }

  static void addStates(JsonObject cell, List<Integer> states) {
    if (!cell.has("states")) cell.add("states", new JsonArray());
    for (int n : states) cell.getAsJsonArray("states").add(n);
  }

  interface Belong { void to(JsonObject cell, List<Object> row); }

  /** The cells of all rows that ask a tag; rows whose cells ask alike share one entry. */
  static JsonArray gather(String file, Map<List<Object>, Supplier<Row>> rows, Belong belong) throws Exception {
    if (CASES) return cases(rows);
    var pool = Executors.newFixedThreadPool(Runtime.getRuntime().availableProcessors());
    var tasks = new LinkedHashMap<List<Object>, Future<List<Cell>>>();
    rows.forEach((key, row) -> tasks.put(key, pool.submit(() -> analyze(row.get()))));
    pool.shutdown();
    var entries = new LinkedHashMap<String, JsonObject>();
    int asking = 0;
    for (var task : tasks.entrySet()) {
      List<Cell> cells;
      try { cells = task.getValue().get(); } catch (ExecutionException e) { System.out.println("FAILED " + e.getCause()); FAILED++; continue; }
      if (!cells.isEmpty()) asking++;
      for (var cell : cells) {
        var entry = new JsonObject();
        entry.add("offset", SupportOracle.json(cell.offset));
        var tags = new JsonArray();
        for (var tag : cell.tags) tags.add(name(tag));
        entry.add("tags", tags);
        entry.add("donors", SupportOracle.json(cell.donors.stream().mapToInt(TagClassOracle::donor).toArray()));
        var key = entry + (task.getKey().size() == 3 ? "" + task.getKey().get(2) : "");
        belong.to(entries.computeIfAbsent(key, k -> entry), task.getKey());
      }
    }
    var out = new JsonArray();
    for (var entry : entries.values()) {
      if (entry.has("states")) entry.add("states", runs(ints(entry.get("states"))));
      out.add(entry);
    }
    System.out.println(file + ": " + asking + " of " + rows.size() + " rows ask a tag, in " + out.size() + " kinds of cells");
    return out;
  }

  static int FAILED;

  // ---- Cases under a pack's tags ----

  static boolean CASES;
  static final int SCENES = 48;

  /** The names in vanilla's tags, by the tag as `name` gives it. */
  static final Map<String, Set<String>> VANILLA = new HashMap<>();

  static void vanilla() throws Exception {
    var tags = read("protocol/tags.json");
    for (var registry : List.of("block", "fluid")) for (var tag : tags.getAsJsonObject("minecraft:" + registry).entrySet()) {
      var names = new HashSet<String>();
      for (int id : ints(tag.getValue())) names.add((registry.equals("block") ? BuiltInRegistries.BLOCK.getKey(BuiltInRegistries.BLOCK.byId(id)) : BuiltInRegistries.FLUID.getKey(BuiltInRegistries.FLUID.byId(id))).getPath());
      VANILLA.put(registry + "/" + tag.getKey().replace("minecraft:", ""), names);
    }
  }

  /** Whether `state` is in a tag of `tags` and was not in vanilla, or the other way round. */
  static boolean changed(BlockState state, Set<TagKey<?>> tags) {
    for (var tag : tags) {
      var own = tag.registry() == (Object) Registries.FLUID ? BuiltInRegistries.FLUID.getKey(state.getFluidState().getType()).getPath() : name(state.getBlock());
      if (in(state, tag) != VANILLA.getOrDefault(name(tag), Set.of()).contains(own)) return true;
    }
    return false;
  }

  /** What the tables leave as in vanilla (`known`), and what they have wrong already. */
  static boolean beyond(Row row, BlockState beside) {
    var block = row.block();
    return block instanceof CeilingHangingSignBlock || block instanceof SpeleothemBlock || block instanceof CreakingHeartBlock
        || known(block, beside, "");
  }

  /** Per row that asks a tag, what vanilla answers in scenes with what the pack put in or out. */
  static JsonArray cases(Map<List<Object>, Supplier<Row>> rows) {
    var out = new JsonArray();
    for (var entry : rows.entrySet()) {
      var row = entry.getValue().get();
      if (row.block() == Blocks.BIG_DRIPLEAF_STEM && !(row instanceof Placement)) continue;
      var random = new Random(row.who.hashCode() + 1);
      int size = row.offsets.length;
      var reps = Arrays.stream(row.classes).map(TagClassOracle::reps).toArray(BlockState[][]::new);
      var asked = new ArrayList<Set<TagKey<?>>>();
      for (int i = 0; i < size; i++) asked.add(new HashSet<>());
      for (int k = 0; k < SCENES; k++) {
        var cells = new BlockState[size];
        for (int i = 0; i < size; i++) cells[i] = ghost(row, reps[i][random.nextInt(reps[i].length)], List.of(), asked.get(i));
        row.answer(cells, row.inputs(random));
      }
      var moved = new ArrayList<List<BlockState>>();
      for (var tags : asked) moved.add(tags.isEmpty() ? List.of() : MOVED.computeIfAbsent(tags, t -> Arrays.stream(STATES).filter(s -> changed(s, t)).toList()));
      if (moved.stream().allMatch(List::isEmpty)) continue;
      for (int k = 0; k < SCENES; k++) {
        var cells = new BlockState[size];
        var skip = false;
        for (int i = 0; i < size; i++) {
          var from = moved.get(i);
          if (!from.isEmpty() && random.nextInt(3) > 0) cells[i] = from.get(random.nextInt(from.size()));
          else cells[i] = random.nextInt(3) == 0 ? STATES[random.nextInt(COUNT)] : reps[i][random.nextInt(reps[i].length)];
          skip |= !from.isEmpty() && changed(cells[i], asked.get(i)) && beyond(row, cells[i]);
        }
        if (skip) continue;
        var inputs = row.inputs(random);
        var line = row.line(row.answer(cells, inputs), inputs);
        var at = new JsonArray();
        for (int i = 0; i < size; i++) { var c = SupportOracle.json(row.offsets[i]); c.add(Block.getId(cells[i])); at.add(c); }
        line.add(at);
        out.add(line);
      }
    }
    System.out.println(out.size() + " cases");
    return out;
  }

  static final Map<Set<TagKey<?>>, List<BlockState>> MOVED = new HashMap<>();

  /** `[from, to]` runs of states. */
  static JsonArray runs(int[] states) {
    Arrays.sort(states);
    var out = new JsonArray();
    for (int i = 0; i < states.length; i++) {
      if (i > 0 && states[i] == states[i - 1] + 1) { out.get(out.size() - 1).getAsJsonArray().set(1, new JsonPrimitive(states[i])); continue; }
      out.add(SupportOracle.json(new int[] {states[i], states[i]}));
    }
    return out;
  }

  public static void main(String[] args) throws Exception {
    MiningToolOracle.initialize();
    SupportOracle.bindFluidTags();
    var field = sun.misc.Unsafe.class.getDeclaredField("theUnsafe");
    field.setAccessible(true);
    UNSAFE = (sun.misc.Unsafe) field.get(null);
    fields();
    if (CASES = args.length > 1) vanilla();
    COUNT = Block.BLOCK_STATE_REGISTRY.size();
    STATES = new BlockState[COUNT];
    for (int n = 0; n < COUNT; n++) STATES[n] = Block.stateById(n);
    SupportOracle.COUNT = ShapeOracle.COUNT = COUNT;
    SupportOracle.STATES = ShapeOracle.STATES = STATES;
    SupportOracle.AIR = ShapeOracle.AIR = Blocks.AIR.defaultBlockState();
    ShapeOracle.REGISTRIES = RegistryAccess.fromRegistryOfRegistries(BuiltInRegistries.REGISTRY);
    var out = FluidOracle.stamped(COUNT);
    long start = System.nanoTime();
    for (var table : List.of("physics/support.json", "worldgen/survival.json", "worldgen/shapes.json", "physics/placement.json")) {
      out.add(table, switch (table) {
        case "physics/support.json" -> survival(table, true);
        case "worldgen/survival.json" -> survival(table, false);
        case "worldgen/shapes.json" -> shapes(table);
        default -> placement(table);
      });
      System.out.println((System.nanoTime() - start) / 1_000_000_000L + " s");
    }
    LEFT.forEach((what, times) -> System.out.println("LEFT " + what + " (" + times + ")"));
    if (FAILED > 0) throw new AssertionError(FAILED + " rows failed");
    var donors = new JsonArray();
    for (int[] d : DONORS) {
      var runs = new JsonArray();
      for (int n = 0; n < COUNT; n++) if (n == 0 || d[n] != d[n - 1]) { runs.add(n); runs.add(d[n]); }
      donors.add(runs);
    }
    out.add("donors", donors);
    if (CASES) out.remove("donors");
    Files.writeString(Path.of(args[0]), new Gson().toJson(out) + "\n");
    System.out.println("PASS: " + DONORS.size() + " sets of stand-ins");
  }
}
