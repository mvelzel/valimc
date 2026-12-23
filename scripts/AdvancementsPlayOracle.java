import com.google.gson.*;
import com.mojang.authlib.GameProfile;
import com.mojang.brigadier.CommandDispatcher;
import com.mojang.brigadier.exceptions.CommandSyntaxException;
import com.mojang.serialization.JsonOps;
import java.nio.file.*;
import java.util.*;
import java.util.function.Predicate;
import net.minecraft.SharedConstants;
import net.minecraft.advancements.*;
import net.minecraft.advancements.triggers.CriteriaTriggers;
import net.minecraft.commands.*;
import net.minecraft.core.*;
import net.minecraft.core.component.DataComponentType;
import net.minecraft.core.component.DataComponents;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.core.registries.Registries;
import net.minecraft.network.RegistryFriendlyByteBuf;
import net.minecraft.network.chat.*;
import net.minecraft.network.protocol.Packet;
import net.minecraft.network.protocol.game.*;
import net.minecraft.resources.*;
import net.minecraft.server.*;
import net.minecraft.server.commands.AdvancementCommands;
import net.minecraft.server.dedicated.*;
import net.minecraft.server.level.*;
import net.minecraft.server.network.ServerGamePacketListenerImpl;
import net.minecraft.server.permissions.LevelBasedPermissionSet;
import net.minecraft.tags.TagKey;
import net.minecraft.util.RandomSource;
import net.minecraft.util.datafix.DataFixers;
import net.minecraft.world.damagesource.*;
import net.minecraft.world.effect.*;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.animal.Animal;
import net.minecraft.world.entity.monster.zombie.Zombie;
import net.minecraft.world.entity.npc.villager.Villager;
import net.minecraft.world.entity.player.Inventory;
import net.minecraft.world.entity.projectile.FishingHook;
import net.minecraft.world.flag.FeatureFlags;
import net.minecraft.world.item.ItemStack;
import net.minecraft.world.item.crafting.*;
import net.minecraft.world.item.enchantment.EnchantmentHelper;
import net.minecraft.world.level.*;
import net.minecraft.world.level.biome.Biome;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.entity.BlockEntity;
import net.minecraft.world.level.block.state.*;
import net.minecraft.world.level.block.state.properties.Property;
import net.minecraft.world.level.entity.EntityTypeTest;
import net.minecraft.world.level.gamerules.*;
import net.minecraft.world.level.levelgen.structure.*;
import net.minecraft.world.phys.*;

/**
 * Advancements in play (VMC-052c), on vanilla's own `PlayerAdvancements`,
 * `CriteriaTriggers` and `AdvancementCommands` with two players whose
 * connections only record.
 *
 *     AdvancementsPlayOracle OUT
 *
 * `sequences`: random awards, revokes, ticks, tabs, rejoins and
 * `/advancement` inputs with every packet, message and reward. `files`:
 * texts and what vanilla makes of them. `events`: for each trigger, events
 * made to pass most of one criterion's conditions, with the criteria vanilla
 * awards for them.
 */
public class AdvancementsPlayOracle {
  static HolderLookup.Provider lookup;
  static RegistryOps<JsonElement> ops;
  static ServerAdvancementManager manager;
  static Server server;
  static World level;
  static Online online;
  static final List<ServerPlayer> players = new ArrayList<>();
  static GameRules rules;
  static JsonArray events = new JsonArray();
  static Random random;

  // What the world is for one event.
  static final Map<BlockPos, BlockState> blocks = new HashMap<>();
  static Holder<Biome> biome;
  static Holder<Structure> structure;
  static ResourceKey<Level> dimension;
  static Entity seen;

  static class Server extends DedicatedServer {
    Server() { super(null, null, null, null, null, null, null, null, null, null); }
    @Override public ServerScoreboard getScoreboard() { return level.board; }
    @Override public Online getPlayerList() { return online; }
    @Override public ServerAdvancementManager getAdvancements() { return manager; }
    @Override public Iterable<ServerLevel> getAllLevels() { return List.of(level); }
    @Override public RegistryAccess.Frozen registryAccess() { return RecipeBookOracle.registries; }
    @Override public ReloadableServerRegistries.Holder reloadableRegistries() { return new ReloadableServerRegistries.Holder(lookup); }
  }

  static class Online extends DedicatedPlayerList {
    Online() { super(null, null, null); }
    @Override public List<ServerPlayer> getPlayers() { return players; }
    @Override public ServerPlayer getPlayerByName(String name) {
      for (var p : players) if (p.getGameProfile().name().equalsIgnoreCase(name)) return p;
      return null;
    }
    @Override public void broadcastSystemMessage(Component message, boolean overlay) { event("chat", wire(new ClientboundSystemChatPacket(message, overlay))); }
  }

  static class Structures extends StructureManager {
    Structures() { super(null, null, null); }
    @Override public StructureStart getStructureWithPieceAt(BlockPos pos, HolderSet<Structure> wanted) { return found(structure != null && wanted.contains(structure)); }
  }
  static StructureStart started;
  static StructureStart found(boolean there) { return there ? started : StructureStart.INVALID_START; }

  static class World extends ServerLevel {
    ServerScoreboard board;
    World() { super(null, null, null, null, null, null, false, 0L, List.of(), false); }
    @Override public MinecraftServer getServer() { return server; }
    @Override public ServerScoreboard getScoreboard() { return board; }
    @Override public GameRules getGameRules() { return rules; }
    @Override public ResourceKey<Level> dimension() { return dimension; }
    @Override public boolean isLoaded(BlockPos pos) { return true; }
    @Override public BlockState getBlockState(BlockPos pos) { return blocks.getOrDefault(pos, Blocks.AIR.defaultBlockState()); }
    @Override public BlockEntity getBlockEntity(BlockPos pos) { return null; }
    @Override public Holder<Biome> getBiome(BlockPos pos) { return biome; }
    @Override public StructureManager structureManager() { return structures; }
    @Override public RandomSource getRandom() { return RandomSource.create(1); }
    @Override public List<ServerPlayer> players() { return players; }
    @Override public net.minecraft.world.flag.FeatureFlagSet enabledFeatures() { return FeatureFlags.DEFAULT_FLAGS; }
    @Override public List<Entity> getEntities(Entity except, AABB box, Predicate<? super Entity> test) { return seen == null ? List.of() : List.of(seen); }
    @SuppressWarnings("unchecked")
    @Override public <T extends Entity> void getEntities(EntityTypeTest<Entity, T> type, Predicate<? super T> selector, List<? super T> result, int max) {
      for (var p : players) {
        var t = type.tryCast(p);
        if (t != null && selector.test(t) && result.size() < max) result.add(t);
      }
    }
  }
  static Structures structures;

  static class Wire extends ServerGamePacketListenerImpl {
    String name;
    Wire() { super(null, null, null, null); }
    @Override public void send(Packet<?> packet) { event("packet", name, wire(packet)); }
  }

  static class Player extends ServerPlayer {
    GameProfile profile;
    PlayerAdvancements advancements;
    Map<EquipmentSlot, ItemStack> worn;
    Entity rides;
    Player() { super(null, null, null, null); }
    @Override public net.minecraft.world.food.FoodData getFoodData() { return new net.minecraft.world.food.FoodData(); }
    @Override public net.minecraft.stats.ServerStatsCounter getStats() { return null; }
    @Override public net.minecraft.stats.ServerRecipeBook getRecipeBook() { return null; }
    @Override public PlayerAdvancements getAdvancements() { return advancements; }
    @Override public GameProfile getGameProfile() { return profile; }
    @Override public UUID getUUID() { return profile.id(); }
    @Override public String getStringUUID() { return profile.id().toString(); }
    @Override public Component getName() { return Component.literal(profile.name()); }
    @Override public ServerLevel level() { return level; }
    @Override public EntityType<?> getType() { return EntityTypes.PLAYER; }
    @Override public boolean isAlive() { return true; }
    @Override public boolean isBaby() { return false; }
    @Override public boolean isSpectator() { return false; }
    @Override public GameType gameMode() { return GameType.SURVIVAL; }
    @Override public int getId() { return profile.name().equals("Alice") ? 1 : 2; }
    @Override public ItemStack getItemBySlot(EquipmentSlot slot) { return worn.getOrDefault(slot, ItemStack.EMPTY); }
    @Override public Entity getVehicle() { return rides; }
    @Override public boolean hasLineOfSight(Entity other) { return true; }
    @Override public float getViewXRot(float partial) { return 0; }
    @Override public float getViewYRot(float partial) { return -90; }
    @Override public void giveExperiencePoints(int points) { if (points != 0) event("experience", profile.name(), points); }
    @Override public void awardRecipesByKey(List<ResourceKey<Recipe<?>>> recipes) {
      var names = new JsonArray();
      recipes.stream().map(r -> r.identifier().toString()).sorted().forEach(names::add);
      if (!names.isEmpty()) event("recipes", profile.name(), names);
    }
  }

  /** Any mob: what a predicate asks of one is what was put in. */
  static class Creature extends Animal {
    EntityType<?> type;
    boolean baby;
    Map<EquipmentSlot, ItemStack> worn;
    Map<DataComponentType<?>, Object> held;
    Entity rides;
    Creature() { super(null, null); }
    @Override public EntityType<?> getType() { return type; }
    @Override public int getAge() { return baby ? -1 : 0; }
    @Override public ItemStack getItemBySlot(EquipmentSlot slot) { return worn.getOrDefault(slot, ItemStack.EMPTY); }
    @Override public Entity getVehicle() { return rides; }
    @Override public float getPickRadius() { return 0; }
    @Override public boolean isSpectator() { return false; }
    @SuppressWarnings("unchecked")
    @Override public <T> T get(DataComponentType<? extends T> type) { return (T) held.get(type); }
    @Override public boolean isFood(ItemStack stack) { return false; }
    @Override public AgeableMob getBreedOffspring(ServerLevel level, AgeableMob partner) { return null; }
  }

  static class Bolt extends LightningBolt {
    int fires;
    Bolt() { super(null, null); }
    @Override public EntityType<?> getType() { return EntityTypes.LIGHTNING_BOLT; }
    @Override public int getBlocksSetOnFire() { return fires; }
  }

  static class Hook extends FishingHook {
    Hook() { super(null, null, 0, 0); }
    @Override public EntityType<?> getType() { return EntityTypes.FISHING_BOBBER; }
    @Override public Entity getHookedIn() { return null; }
  }

  /** Records what triggers award and keeps every listener. */
  static class Tracker extends PlayerAdvancements {
    TreeSet<String> awarded = new TreeSet<>();
    Tracker(Path file, ServerPlayer player) { super(null, online, manager, file, player); }
    @Override public boolean award(AdvancementHolder holder, String criterion) {
      if (awarded != null) awarded.add(holder.id() + " " + criterion);
      return false;
    }
  }

  static void event(Object... parts) {
    var row = new JsonArray();
    for (var part : parts) {
      if (part instanceof JsonElement e) row.add(e);
      else if (part instanceof Number n) row.add(n);
      else row.add(part.toString());
    }
    events.add(row);
  }

  @SuppressWarnings({"rawtypes", "unchecked"})
  static String wire(Packet<?> packet) {
    var registries = RecipeBookOracle.registries;
    return RecipeBookOracle.hex(GameProtocols.CLIENTBOUND_TEMPLATE.bind(b -> new RegistryFriendlyByteBuf(b, registries)).codec().mapStream(b -> b), (Packet) packet);
  }

  static sun.misc.Unsafe unsafe;
  @SuppressWarnings("unchecked")
  static <T> T raw(Class<T> type) throws Exception { return (T) unsafe.allocateInstance(type); }
  static void put(Object of, Class<?> owner, String name, Object value) throws Exception {
    unsafe.putObject(of, unsafe.objectFieldOffset(owner.getDeclaredField(name)), value);
  }

  static void place(Entity entity, Vec3 at) throws Exception {
    put(entity, Entity.class, "type", entity.getType());
    put(entity, Entity.class, "position", at);
    put(entity, Entity.class, "blockPosition", BlockPos.containing(at));
    put(entity, Entity.class, "passengers", com.google.common.collect.ImmutableList.of());
    entity.mainSupportingBlockPos = Optional.empty();
    entity.setBoundingBox(new AABB(at.x - .3, at.y, at.z - .3, at.x + .3, at.y + 1.8, at.z + .3));
  }

  static Player player(String name, long id) throws Exception {
    var p = raw(Player.class);
    p.profile = new GameProfile(new UUID(0, id), name);
    put(p, net.minecraft.world.entity.player.Player.class, "gameProfile", p.profile);
    p.worn = new EnumMap<>(EquipmentSlot.class);
    var c = raw(Wire.class);
    c.name = name;
    p.connection = c;
    place(p, new Vec3(10.5, 64, -3.25));
    return p;
  }

  // ---- Sequences

  static CommandSourceStack source(ServerPlayer player, List<JsonObject> messages) {
    var sink = new CommandSource() {
      boolean broadcast;
      public void sendSystemMessage(Component message) {
        var m = new JsonObject();
        m.addProperty("packet", wire(new ClientboundSystemChatPacket(message, false)));
        m.addProperty("broadcast", broadcast);
        broadcast = false;
        messages.add(m);
      }
      public boolean acceptsSuccess() { return true; }
      public boolean acceptsFailure() { return true; }
      public boolean shouldInformAdmins() { broadcast = true; return false; }
    };
    return new CommandSourceStack(sink, new Vec3(10.5, 64, -3.25), Vec2.ZERO, level, LevelBasedPermissionSet.OWNER, server, player);
  }

  static PlayerAdvancements load(Path file, ServerPlayer player) {
    return new PlayerAdvancements(DataFixers.getDataFixer(), online, manager, file, player);
  }

  static final String[] MODES = {"only", "from", "until", "through"};

  static String input(Random random, List<AdvancementHolder> pool) {
    var action = random.nextInt(3) == 0 ? "revoke" : "grant";
    var target = List.of("Alice", "Bob", "@a", "@s", "@a[advancements={story/root=true}]", "@a[advancements={story/root={crafting_table=false}}]").get(random.nextInt(6));
    var one = pool.get(random.nextInt(pool.size()));
    var id = one.id().toString();
    if (random.nextInt(12) == 0) return "advancement " + action + " " + target + " everything";
    if (random.nextInt(12) == 0) return "advancement " + action + " " + target + " only minecraft:nope";
    if (random.nextInt(12) == 0) return "advancement " + action + " " + target + " only " + id + " nope";
    if (random.nextInt(3) == 0) {
      var names = new ArrayList<>(new TreeSet<>(one.value().criteria().keySet()));
      return "advancement " + action + " " + target + " only " + id + " " + StringArgument.quote(names.get(random.nextInt(names.size())));
    }
    return "advancement " + action + " " + target + " " + MODES[random.nextInt(4)] + " " + id;
  }
  static class StringArgument {
    static String quote(String name) { return "\"" + name + "\""; }
  }

  static JsonObject sequence(long seed, List<AdvancementHolder> all, CommandDispatcher<CommandSourceStack> dispatcher, Path folder) throws Exception {
    var random = new Random(seed);
    // Neighbours in the order of ids share trees; displays and recipes both.
    var shown = all.stream().filter(h -> h.value().display().isPresent()).toList();
    var hidden = all.stream().filter(h -> h.value().display().isEmpty()).toList();
    var pool = new ArrayList<AdvancementHolder>();
    int from = random.nextInt(shown.size() - 25);
    pool.addAll(shown.subList(from, from + 25));
    for (int i = 0; i < 8; i++) pool.add(shown.get(random.nextInt(shown.size())));
    for (int i = 0; i < 8; i++) pool.add(hidden.get(random.nextInt(hidden.size())));
    for (var h : all) if (h.id().toString().equals("minecraft:recipes/root") || h.value().isRoot()) pool.add(h);
    rules.set(GameRules.SHOW_ADVANCEMENT_MESSAGES, true, null);
    players.clear();
    var files = new HashMap<ServerPlayer, Path>();
    for (int i = 1; i <= 2; i++) {
      var p = player(i == 1 ? "Alice" : "Bob", i);
      var file = folder.resolve(seed + "-" + i + ".json");
      files.put(p, file);
      p.advancements = load(file, p);
      players.add(p);
    }
    var rows = new JsonArray();
    for (int i = 0; i < 160; i++) {
      var row = new JsonObject();
      var op = new JsonArray();
      events = new JsonArray();
      int kind = random.nextInt(100);
      var p = (Player) players.get(random.nextInt(2));
      var name = p.profile.name();
      if (kind < 45) {
        var holder = pool.get(random.nextInt(pool.size()));
        var names = new ArrayList<>(new TreeSet<>(holder.value().criteria().keySet()));
        var criterion = names.get(random.nextInt(names.size()));
        boolean grants = random.nextInt(4) != 0;
        op.add(grants ? "award" : "revoke");
        op.add(name);
        op.add(holder.id().toString());
        op.add(criterion);
        row.addProperty("result", grants ? p.advancements.award(holder, criterion) : p.advancements.revoke(holder, criterion));
      } else if (kind < 75) {
        op.add("flush");
        op.add(name);
        p.advancements.flushDirty(p, true);
      } else if (kind < 80) {
        var holder = pool.get(random.nextInt(pool.size()));
        op.add("tab");
        op.add(name);
        op.add(holder.id().toString());
        p.advancements.setSelectedTab(holder);
      } else if (kind < 84) {
        op.add("rejoin");
        op.add(name);
        p.advancements.save();
        p.advancements = load(files.get(p), p);
      } else if (kind < 86) {
        boolean on = random.nextBoolean();
        rules.set(GameRules.SHOW_ADVANCEMENT_MESSAGES, on, null);
        op.add("rule");
        op.add(on);
      } else {
        var input = input(random, pool);
        op.add("command");
        op.add(input);
        var messages = new ArrayList<JsonObject>();
        var source = source(players.get(0), messages);
        try {
          row.addProperty("result", dispatcher.execute(input, source));
        } catch (CommandSyntaxException e) {
          if (e.getCursor() >= 0) throw new AssertionError("parse failure: " + input + ": " + e.getMessage());
          source.sendFailure(ComponentUtils.fromMessage(e.getRawMessage()));
        }
        row.add("messages", new Gson().toJsonTree(messages));
      }
      row.add("op", op);
      row.add("events", events);
      rows.add(row);
    }
    var out = new JsonObject();
    out.add("rows", rows);
    var saved = new JsonObject();
    for (var p : players) {
      p.getAdvancements().save();
      saved.addProperty(((Player) p).profile.name(), Files.readString(files.get(p)));
    }
    out.add("saved", saved);
    return out;
  }

  static final String[] FILES = {
    "", "{", "[]", "{}", "{\"DataVersion\":VERSION}",
    "{\"minecraft:story/root\":{\"criteria\":{\"crafting_table\":\"2026-01-02 03:04:05 +0100\"},\"done\":true},\"DataVersion\":VERSION}",
    "{\"minecraft:story/root\":{\"criteria\":{\"crafting_table\":\"2026-01-02 03:04:05 +0000\"},\"done\":false},\"DataVersion\":VERSION}",
    "{\"story/root\":{\"criteria\":{\"crafting_table\":\"2026-07-02 03:04:05 -0330\"}},\"DataVersion\":VERSION}",
    "{\"minecraft:story/root\":{\"criteria\":{\"nope\":\"2026-01-02 03:04:05 +0100\",\"crafting_table\":\"2026-01-02 03:04:05 +0100\"},\"done\":true},\"DataVersion\":VERSION}",
    "{\"minecraft:nope\":{\"criteria\":{\"x\":\"2026-01-02 03:04:05 +0100\"},\"done\":true},\"minecraft:end/root\":{\"criteria\":{\"entered_end\":\"2026-01-02 03:04:05 +0100\"},\"done\":true},\"DataVersion\":VERSION}",
    "{\"minecraft:story/root\":{\"criteria\":{\"crafting_table\":\"2026-01-02\"},\"done\":true},\"minecraft:end/root\":{\"criteria\":{\"entered_end\":\"2026-01-02 03:04:05 +0100\"},\"done\":true},\"DataVersion\":VERSION}",
    "{\"minecraft:story/root\":{\"criteria\":[],\"done\":true},\"DataVersion\":VERSION}",
    "{\"minecraft:story/root\":{\"criteria\":{\"crafting_table\":\"2026-01-02 03:04:05 +0100\"},\"done\":\"yes\"},\"DataVersion\":VERSION}",
    "{\"minecraft:story/root\":7,\"DataVersion\":VERSION}",
    "{\"Not An Id\":{\"criteria\":{},\"done\":true},\"minecraft:end/root\":{\"criteria\":{\"entered_end\":\"2026-01-02 03:04:05 +0100\"},\"done\":true},\"DataVersion\":VERSION}",
    "{\"minecraft:adventure/adventuring_time\":{\"criteria\":{\"minecraft:plains\":\"2026-01-02 23:59:59 +0100\",\"minecraft:desert\":\"2026-12-31 23:59:59 -0100\"},\"done\":false},\"DataVersion\":VERSION}",
    "{\"minecraft:story/root\":{\"criteria\":{},\"done\":false},\"DataVersion\":VERSION,\"minecraft:end/root\":{\"criteria\":{\"entered_end\":\"2024-02-29 03:04:05 +0100\"},\"done\":true}}",
  };

  static JsonArray files(Path folder) throws Exception {
    var rows = new JsonArray();
    var version = Integer.toString(SharedConstants.getCurrentVersion().dataVersion().version());
    for (int i = 0; i < FILES.length; i++) {
      var file = folder.resolve("file" + i + ".json");
      var text = FILES[i].replace("VERSION", version);
      Files.writeString(file, text);
      var p = player("Alice", 1);
      load(file, p).save();
      var row = new JsonObject();
      row.addProperty("text", text);
      row.addProperty("read", Files.readString(file));
      rows.add(row);
    }
    return rows;
  }

  // ---- Events

  /** Most of the time, so that single conditions fail too. */
  static boolean most() { return random.nextInt(9) != 0; }
  static <T> T one(List<T> values) { return values.get(random.nextInt(values.size())); }

  static <T> List<Holder<T>> holders(ResourceKey<? extends Registry<T>> key, JsonElement names) {
    // Damage types with their tags are the network's.
    HolderLookup.RegistryLookup<T> registry = key.equals(Registries.DAMAGE_TYPE) ? RecipeBookOracle.registries.lookupOrThrow(key) : lookup.lookupOrThrow(key);
    var out = new ArrayList<Holder<T>>();
    if (names == null) registry.listElements().forEach(out::add);
    else if (names instanceof JsonArray array) array.forEach(n -> out.addAll(holders(key, n)));
    else {
      var name = names.getAsString();
      if (name.startsWith("#")) registry.getOrThrow(TagKey.create(key, Identifier.parse(name.substring(1)))).forEach(out::add);
      else out.add(registry.getOrThrow(ResourceKey.create(key, Identifier.parse(name))));
    }
    return out;
  }
  static <T> Holder<T> pick(ResourceKey<? extends Registry<T>> key, JsonElement names) {
    return one(holders(key, names != null && most() ? names : null));
  }
  static String name(Holder<?> holder) { return holder.unwrapKey().orElseThrow().identifier().toString(); }

  /** A number near the bounds, of either side. */
  static double number(JsonElement bounds) {
    if (bounds == null) return random.nextInt(64) - 32;
    if (bounds.isJsonPrimitive()) return bounds.getAsDouble() + (most() ? 0 : random.nextInt(3) - 1);
    var o = bounds.getAsJsonObject();
    boolean low = o.has("min") && (!o.has("max") || random.nextBoolean());
    double edge = o.get(low ? "min" : "max").getAsDouble();
    double by = switch (random.nextInt(6)) { case 0 -> -1; case 1 -> 0; case 2 -> .25; case 3 -> 1; default -> 7; };
    return edge + (low ? by : -by);
  }

  static ItemStack stack(JsonElement predicate) {
    var p = predicate == null ? new JsonObject() : predicate.getAsJsonObject();
    ItemStack stack;
    do stack = new ItemStack(pick(Registries.ITEM, p.get("items"))); while (stack.isEmpty());
    if (p.has("components"))
      for (var e : p.getAsJsonObject("components").entrySet()) if (most()) set(stack, e.getKey(), e.getValue());
    if (p.has("predicates") && p.getAsJsonObject("predicates").has("minecraft:enchantments"))
      for (var e : p.getAsJsonObject("predicates").getAsJsonArray("minecraft:enchantments")) {
        var levels = e.getAsJsonObject().get("levels");
        int n = levels == null ? 1 : (int) number(levels);
        var enchantment = pick(Registries.ENCHANTMENT, e.getAsJsonObject().get("enchantments"));
        if (n > 0) EnchantmentHelper.updateEnchantments(stack, m -> m.set(enchantment, Math.min(n, 255)));
      }
    return stack;
  }
  @SuppressWarnings({"rawtypes", "unchecked"})
  static void set(ItemStack stack, String name, JsonElement value) {
    DataComponentType type = BuiltInRegistries.DATA_COMPONENT_TYPE.getValue(Identifier.parse(name));
    stack.set(type, type.codecOrThrow().parse(ops, value).getOrThrow());
  }

  @SuppressWarnings({"rawtypes", "unchecked"})
  static BlockState state(JsonElement names, JsonElement properties) {
    var state = pick(Registries.BLOCK, names).value().defaultBlockState();
    if (properties != null)
      for (var e : properties.getAsJsonObject().entrySet()) {
        Property property = state.getBlock().getStateDefinition().getProperty(e.getKey());
        if (property == null) continue;
        var values = List.copyOf(property.getPossibleValues());
        Comparable value = most() ? (Comparable) property.getValue(e.getValue().getAsString()).orElseThrow() : (Comparable) values.get(random.nextInt(values.size()));
        state = (BlockState) state.setValue(property, value);
      }
    return state;
  }

  /** The world made to fit a location predicate at `at`; the place moved to fit its position. */
  static Vec3 locate(JsonObject p, Vec3 at) {
    if (p.has("position")) {
      var by = p.getAsJsonObject("position");
      at = new Vec3(by.has("x") ? number(by.get("x")) : at.x, by.has("y") ? number(by.get("y")) : at.y, by.has("z") ? number(by.get("z")) : at.z);
    }
    if (p.has("dimension") && most()) dimension = ResourceKey.create(Registries.DIMENSION, Identifier.parse(p.get("dimension").getAsString()));
    if (p.has("biomes")) biome = pick(Registries.BIOME, p.get("biomes"));
    if (p.has("structures")) structure = pick(Registries.STRUCTURE, p.get("structures"));
    var pos = BlockPos.containing(at);
    if (p.has("smokey") && most() == p.get("smokey").getAsBoolean()) blocks.put(pos.below(), Blocks.CAMPFIRE.defaultBlockState());
    if (p.has("block")) blocks.put(pos, state(p.getAsJsonObject("block").get("blocks"), p.getAsJsonObject("block").get("state")));
    return at;
  }

  static void wear(Map<EquipmentSlot, ItemStack> worn, JsonObject equipment) {
    for (var e : equipment.entrySet()) if (most()) worn.put(EquipmentSlot.byName(e.getKey()), stack(e.getValue()));
  }

  static JsonObject plain(JsonElement predicate) {
    var out = new JsonObject();
    if (predicate != null) predicate.getAsJsonObject().entrySet().forEach(e -> out.add(e.getKey().replace("minecraft:", ""), e.getValue()));
    return out;
  }

  /** The entity predicates in a loot condition, made one that passes most. */
  static JsonObject entity(JsonElement condition) {
    if (condition == null) return new JsonObject();
    var c = condition.getAsJsonObject();
    return switch (c.get("type").getAsString().replace("minecraft:", "")) {
      case "entity_properties" -> plain(c.get("predicate"));
      case "inverted" -> random.nextInt(3) == 0 ? entity(c.get("term")) : new JsonObject();
      case "any_of" -> entity(one(c.getAsJsonArray("terms").asList()));
      case "all_of" -> {
        var out = new JsonObject();
        for (var term : c.getAsJsonArray("terms")) entity(term).entrySet().forEach(e -> out.add(e.getKey(), e.getValue()));
        yield out;
      }
      default -> throw new AssertionError(c);
    };
  }

  static Vec3 away(JsonObject distance) {
    double h = distance.has("horizontal") ? number(distance.get("horizontal")) : distance.has("absolute") ? number(distance.get("absolute")) : 0;
    if (h == 0) h = random.nextInt(6);
    double angle = random.nextInt(8) * Math.PI / 4;
    double x = distance.has("x") ? number(distance.get("x")) : h * Math.cos(angle), z = distance.has("z") ? number(distance.get("z")) : h * Math.sin(angle);
    double y = distance.has("y") ? number(distance.get("y")) : distance.has("absolute") ? random.nextInt(4) : random.nextInt(12) - 6;
    return new Vec3(x, random.nextInt(4) == 0 ? -y : y, z);
  }

  static Creature creature(JsonElement condition, Vec3 near) throws Exception { return creature(entity(condition), near); }
  static Creature creature(JsonObject p, Vec3 near) throws Exception {
    var c = raw(Creature.class);
    c.type = pick(Registries.ENTITY_TYPE, p.get("entity_type")).value();
    c.baby = random.nextInt(4) == 0;
    c.worn = new EnumMap<>(EquipmentSlot.class);
    c.held = new HashMap<>();
    place(c, near.add(away(p.has("distance") ? p.getAsJsonObject("distance") : new JsonObject())));
    if (p.has("equipment")) wear(c.worn, p.getAsJsonObject("equipment"));
    if (p.has("components") && most())
      for (var e : p.getAsJsonObject("components").entrySet()) {
        var type = BuiltInRegistries.DATA_COMPONENT_TYPE.getValue(Identifier.parse(e.getKey()));
        c.held.put(type, type.codecOrThrow().parse(ops, e.getValue()).getOrThrow());
      }
    if (p.has("vehicle") && most()) c.rides = creature(plain(p.get("vehicle")), near);
    if (p.has("passenger") && most())
      put(c, Entity.class, "passengers", com.google.common.collect.ImmutableList.of(creature(new JsonObject(), near), creature(plain(p.get("passenger")), near)));
    return c;
  }

  @SuppressWarnings({"rawtypes", "unchecked"})
  static JsonObject row(Entity entity) {
    var row = new JsonObject();
    row.addProperty("type", EntityType.getKey(entity.getType()).toString());
    row.add("position", row(entity.position()));
    row.addProperty("baby", entity instanceof LivingEntity l && l.isBaby());
    row.addProperty("on_ground", entity.onGround());
    var worn = entity instanceof Creature c ? c.worn : entity instanceof Player p ? p.worn : Map.<EquipmentSlot, ItemStack>of();
    var equipment = new JsonObject();
    worn.forEach((slot, stack) -> equipment.addProperty(slot.getName(), row(stack)));
    row.add("equipment", equipment);
    var components = new JsonObject();
    if (entity instanceof Creature c)
      c.held.forEach((type, value) -> components.add(BuiltInRegistries.DATA_COMPONENT_TYPE.getKey(type).toString(), ((DataComponentType<Object>) (DataComponentType) type).codecOrThrow().encodeStart(ops, value).getOrThrow()));
    row.add("components", components);
    if (entity.getVehicle() != null) row.add("vehicle", row(entity.getVehicle()));
    if (!(entity instanceof Player)) row.add("passengers", rows(entity.getPassengers()));
    if (entity instanceof Bolt b) row.addProperty("blocks_on_fire", b.fires);
    return row;
  }
  static JsonArray rows(Collection<? extends Entity> entities) {
    var rows = new JsonArray();
    entities.forEach(e -> rows.add(row(e)));
    return rows;
  }
  static String row(ItemStack stack) { return RecipeBookOracle.hex(ItemStack.STREAM_CODEC, stack); }
  static JsonArray row(Vec3 v) {
    var row = new JsonArray();
    row.add(v.x);
    row.add(v.y);
    row.add(v.z);
    return row;
  }

  static DamageSource source(JsonObject p, JsonObject row, Vec3 near) throws Exception {
    JsonElement tag = null;
    if (p != null && p.has("tags")) for (var t : p.getAsJsonArray("tags")) if (t.getAsJsonObject().get("expected").getAsBoolean()) tag = t.getAsJsonObject().get("id");
    var type = pick(Registries.DAMAGE_TYPE, tag);
    var direct = p == null && random.nextBoolean() ? null : creature(plain(p == null ? null : p.get("direct_entity")), near);
    var source = new JsonObject();
    source.addProperty("type", name(type));
    if (direct != null) source.add("direct", row(direct));
    row.add("source", source);
    return new DamageSource(type, direct, direct);
  }

  /** Conditions over a block and the tool used on it. */
  static ItemStack onBlock(JsonElement condition, BlockPos pos) {
    if (condition == null) return null;
    var c = condition.getAsJsonObject();
    switch (c.get("type").getAsString().replace("minecraft:", "")) {
      case "all_of" -> {
        ItemStack tool = null;
        for (var term : c.getAsJsonArray("terms")) {
          var found = onBlock(term, pos);
          if (found != null) tool = found;
        }
        return tool;
      }
      case "any_of" -> { return onBlock(one(c.getAsJsonArray("terms").asList()), pos); }
      case "match_tool" -> { return stack(c.get("predicate")); }
      case "match_block" -> blocks.put(pos, state(c.get("blocks"), c.get("state")));
      case "location_check" -> {
        java.util.function.ToIntFunction<String> offset = n -> c.has(n) ? c.get(n).getAsInt() : 0;
        locate(c.getAsJsonObject("predicate"), Vec3.atCenterOf(pos.offset(offset.applyAsInt("offsetX"), offset.applyAsInt("offsetY"), offset.applyAsInt("offsetZ"))));
      }
      default -> throw new AssertionError(c);
    }
    return null;
  }

  static ResourceKey<Level> dimension(JsonElement wanted) {
    return wanted != null && most() ? ResourceKey.create(Registries.DIMENSION, Identifier.parse(wanted.getAsString())) : one(List.of(Level.OVERWORLD, Level.NETHER, Level.END));
  }
  static String name(ResourceKey<?> key) { return key.identifier().toString(); }

  static JsonObject damage(JsonObject c, JsonObject row, float[] amounts) {
    var p = c.has("damage") ? c.getAsJsonObject("damage") : new JsonObject();
    amounts[0] = (float) Math.max(0, number(p.get("dealt")));
    amounts[1] = (float) Math.max(0, number(p.get("taken")));
    boolean blocked = p.has("blocked") && most() == p.get("blocked").getAsBoolean();
    row.addProperty("dealt", amounts[0]);
    row.addProperty("taken", amounts[1]);
    row.addProperty("blocked", blocked);
    return p.has("type") ? p.getAsJsonObject("type") : null;
  }

  static JsonObject happen(Player p, Tracker tracker, String trigger, JsonObject c) throws Exception {
    blocks.clear();
    biome = pick(Registries.BIOME, null);
    structure = null;
    seen = null;
    dimension = dimension(null);
    var at = new Vec3(random.nextInt(2000) - 1000 + .5, 64, random.nextInt(2000) - 1000 + .5);
    var self = entity(c.get("player"));
    if (self.has("location")) at = locate(self.getAsJsonObject("location"), at);
    place(p, at);
    unsafe.putBoolean(p, unsafe.objectFieldOffset(Entity.class.getDeclaredField("onGround")), most());
    p.worn.clear();
    p.rides = null;
    if (self.has("stepping_on")) locate(self.getAsJsonObject("stepping_on"), Vec3.atCenterOf(p.getOnPos()));
    if (self.has("equipment")) wear(p.worn, self.getAsJsonObject("equipment"));
    if (self.has("vehicle") && most()) p.rides = creature(plain(self.get("vehicle")), at);
    var row = new JsonObject();
    if (self.has("type_specific/player")) {
      seen = creature(plain(self.getAsJsonObject("type_specific/player").get("looking_at")), at);
      place(seen, at.add(random.nextInt(4) == 0 ? -5 : 5, -1, 0));
      if (seen.getX() > at.x) row.add("looking_at", row(seen));
    }
    tracker.awarded.clear();
    var item = c.get("item");
    switch (trigger) {
      case "location", "slept_in_bed", "hero_of_the_village", "avoid_vibration", "tick", "started_riding" -> {
        var by = switch (trigger) {
          case "location" -> CriteriaTriggers.LOCATION;
          case "slept_in_bed" -> CriteriaTriggers.SLEPT_IN_BED;
          case "hero_of_the_village" -> CriteriaTriggers.RAID_WIN;
          case "avoid_vibration" -> CriteriaTriggers.AVOID_VIBRATION;
          case "tick" -> CriteriaTriggers.TICK;
          default -> null;
        };
        if (by == null) CriteriaTriggers.START_RIDING_TRIGGER.trigger(p);
        else by.trigger(p);
      }
      case "player_killed_entity", "entity_killed_player", "kill_mob_near_sculk_catalyst" -> {
        var other = creature(c.get("entity"), at);
        row.add("entity", row(other));
        var by = trigger.equals("player_killed_entity") ? CriteriaTriggers.PLAYER_KILLED_ENTITY : trigger.equals("entity_killed_player") ? CriteriaTriggers.ENTITY_KILLED_PLAYER : CriteriaTriggers.KILL_MOB_NEAR_SCULK_CATALYST;
        by.trigger(p, other, source(c.has("killing_blow") ? c.getAsJsonObject("killing_blow") : null, row, at));
      }
      case "enter_block", "slide_down_block" -> {
        var state = state(c.get("blocks"), null);
        row.addProperty("blocks", Block.getId(state));
        if (trigger.equals("enter_block")) CriteriaTriggers.ENTER_BLOCK.trigger(p, state);
        else CriteriaTriggers.HONEY_BLOCK_SLIDE.trigger(p, state);
      }
      case "inventory_changed" -> {
        var inventory = new Inventory(p, new EntityEquipment());
        var changed = new JsonObject();
        int filled = random.nextInt(8) == 0 ? 36 : random.nextInt(4);
        for (int i = 0; i < filled; i++) inventory.setItem(i, stack(null));
        if (c.has("items")) for (var wanted : c.getAsJsonArray("items")) if (most()) inventory.setItem(random.nextInt(36), stack(wanted));
        for (int i = 0; i < 36; i++) if (!inventory.getItem(i).isEmpty()) changed.addProperty("" + i, row(inventory.getItem(i)));
        row.add("slots", changed);
        for (int i = 0; i < 36; i++) if (!inventory.getItem(i).isEmpty()) CriteriaTriggers.INVENTORY_CHANGED.trigger(p, inventory, inventory.getItem(i));
      }
      case "recipe_unlocked" -> {
        var recipe = pick(Registries.RECIPE, c.get("recipes"));
        row.addProperty("recipes", name(recipe));
        CriteriaTriggers.RECIPE_UNLOCKED.trigger(p, new RecipeHolder<>(recipe.unwrapKey().orElseThrow(), null));
      }
      case "recipe_crafted", "crafter_recipe_crafted" -> {
        var recipe = pick(Registries.RECIPE, c.get("recipes"));
        row.addProperty("recipes", name(recipe));
        var used = new ArrayList<ItemStack>();
        if (c.has("ingredients")) c.getAsJsonArray("ingredients").forEach(i -> used.add(stack(i)));
        if (random.nextInt(4) == 0) used.add(stack(null));
        var ingredients = new JsonArray();
        used.forEach(s -> ingredients.add(row(s)));
        row.add("ingredients", ingredients);
        (trigger.equals("recipe_crafted") ? CriteriaTriggers.RECIPE_CRAFTED : CriteriaTriggers.CRAFTER_RECIPE_CRAFTED).trigger(p, recipe.unwrapKey().orElseThrow(), used);
      }
      case "player_hurt_entity", "entity_hurt_player" -> {
        var amounts = new float[2];
        var by = damage(c, row, amounts);
        var source = source(by, row, at);
        boolean blocked = row.get("blocked").getAsBoolean();
        if (trigger.equals("player_hurt_entity")) CriteriaTriggers.PLAYER_HURT_ENTITY.trigger(p, creature(c.get("entity"), at), source, amounts[0], amounts[1], blocked);
        else CriteriaTriggers.ENTITY_HURT_PLAYER.trigger(p, source, amounts[0], amounts[1], blocked);
      }
      case "enchanted_item" -> CriteriaTriggers.ENCHANTED_ITEM.trigger(p, stack(item), 3);
      case "brewed_potion" -> CriteriaTriggers.BREWED_POTION.trigger(p, net.minecraft.world.item.alchemy.PotionContents.EMPTY);
      case "cured_zombie_villager" -> {
        var zombie = raw(Zombie.class);
        var villager = raw(Villager.class);
        place(zombie, at);
        place(villager, at);
        CriteriaTriggers.CURED_ZOMBIE_VILLAGER.trigger(p, zombie, villager);
      }
      case "villager_trade" -> {
        var villager = raw(Villager.class);
        place(villager, at);
        CriteriaTriggers.TRADE.trigger(p, villager, stack(item));
      }
      case "filled_bucket", "consume_item", "used_totem", "shot_crossbow", "using_item", "item_durability_changed" -> {
        var stack = stack(item);
        row.addProperty("item", row(stack));
        switch (trigger) {
          case "filled_bucket" -> CriteriaTriggers.FILLED_BUCKET.trigger(p, stack);
          case "consume_item" -> CriteriaTriggers.CONSUME_ITEM.trigger(p, stack);
          case "used_totem" -> CriteriaTriggers.USED_TOTEM.trigger(p, stack);
          case "shot_crossbow" -> CriteriaTriggers.SHOT_CROSSBOW.trigger(p, stack);
          case "using_item" -> CriteriaTriggers.USING_ITEM.trigger(p, stack);
          default -> CriteriaTriggers.ITEM_DURABILITY_CHANGED.trigger(p, stack, 5);
        }
      }
      case "fishing_rod_hooked" -> {
        var items = new ArrayList<ItemStack>();
        for (int i = random.nextInt(3); i >= 0; i--) items.add(stack(i == 0 ? item : null));
        var list = new JsonArray();
        items.forEach(s -> list.add(row(s)));
        row.add("items", list);
        var hook = raw(Hook.class);
        place(hook, at);
        CriteriaTriggers.FISHING_ROD_HOOKED.trigger(p, stack(null), hook, items);
      }
      case "construct_beacon", "spear_mobs" -> {
        int n = (int) number(c.get(trigger.equals("spear_mobs") ? "count" : "level"));
        row.addProperty("number", n);
        if (trigger.equals("spear_mobs")) CriteriaTriggers.SPEAR_MOBS_TRIGGER.trigger(p, n);
        else CriteriaTriggers.CONSTRUCT_BEACON.trigger(p, n);
      }
      case "summoned_entity", "tame_animal" -> {
        var other = creature(c.get("entity"), at);
        row.add("entity", row(other));
        if (trigger.equals("tame_animal")) CriteriaTriggers.TAME_ANIMAL.trigger(p, other);
        else CriteriaTriggers.SUMMONED_ENTITY.trigger(p, other);
      }
      case "bred_animals" -> {
        var parent = creature(c.get("parent"), at);
        var partner = random.nextInt(4) == 0 ? creature((JsonElement) null, at) : creature(c.get("partner"), at);
        var child = random.nextInt(3) == 0 ? null : creature(c.get("child"), at);
        row.add("parent", row(parent));
        row.add("partner", row(partner));
        if (child != null) row.add("child", row(child));
        CriteriaTriggers.BRED_ANIMALS.trigger(p, parent, partner, child);
      }
      case "changed_dimension" -> {
        var from = dimension(c.get("from"));
        var to = dimension(c.get("to"));
        row.addProperty("from", name(from));
        row.addProperty("to", name(to));
        CriteriaTriggers.CHANGED_DIMENSION.trigger(p, from, to);
      }
      case "placed_block", "item_used_on_block", "allay_drop_item_on_block" -> {
        var pos = p.blockPosition().offset(2, 1, 0);
        var tool = onBlock(c.get("location"), pos);
        if (tool == null) tool = stack(null);
        var where = new JsonArray();
        for (int n : new int[] {pos.getX(), pos.getY(), pos.getZ()}) where.add(n);
        row.add("position", where);
        row.addProperty("tool", row(tool));
        row.addProperty("smokey", CampfireBlock.isSmokeyPos(level, pos));
        (trigger.equals("placed_block") ? CriteriaTriggers.PLACED_BLOCK : trigger.equals("item_used_on_block") ? CriteriaTriggers.ITEM_USED_ON_BLOCK : CriteriaTriggers.ALLAY_DROP_ITEM_ON_BLOCK).trigger(p, pos, tool);
      }
      case "bee_nest_destroyed" -> {
        var state = state(c.get("blocks"), null);
        var tool = stack(item);
        int bees = (int) number(c.get("num_bees_inside"));
        row.addProperty("blocks", Block.getId(state));
        row.addProperty("item", row(tool));
        row.addProperty("number", bees);
        CriteriaTriggers.BEE_NEST_DESTROYED.trigger(p, state, tool, bees);
      }
      case "effects_changed" -> {
        var active = new HashMap<Holder<MobEffect>, MobEffectInstance>();
        boolean all = random.nextBoolean();
        if (c.has("effects"))
          for (var e : c.getAsJsonObject("effects").keySet())
            if (all || random.nextInt(20) != 0) {
              var effect = holders(Registries.MOB_EFFECT, new JsonPrimitive(e)).get(0);
              active.put(effect, new MobEffectInstance(effect, 100));
            }
        put(p, LivingEntity.class, "activeEffects", active);
        var list = new JsonArray();
        active.keySet().forEach(h -> list.add(name(h)));
        row.add("effects", list);
        var by = c.has("source") || random.nextInt(4) == 0 ? creature(c.get("source"), at) : null;
        if (by != null) row.add("entity", row(by));
        CriteriaTriggers.EFFECTS_CHANGED.trigger(p, by);
      }
      case "nether_travel", "fall_from_height", "ride_entity_in_lava", "levitation", "fall_after_explosion" -> {
        var from = at.add(away(c.has("distance") ? c.getAsJsonObject("distance") : new JsonObject()));
        if (c.has("start_position")) from = most() ? new Vec3(from.x, number(c.getAsJsonObject("start_position").getAsJsonObject("position").get("y")), from.z) : from;
        row.add("start", row(from));
        switch (trigger) {
          case "nether_travel" -> CriteriaTriggers.NETHER_TRAVEL.trigger(p, from);
          case "fall_from_height" -> CriteriaTriggers.FALL_FROM_HEIGHT.trigger(p, from);
          case "ride_entity_in_lava" -> CriteriaTriggers.RIDE_ENTITY_IN_LAVA_TRIGGER.trigger(p, from);
          case "levitation" -> CriteriaTriggers.LEVITATION.trigger(p, from, 20);
          default -> {
            var cause = random.nextInt(6) == 0 ? null : creature(c.get("cause"), at);
            if (cause != null) row.add("entity", row(cause));
            CriteriaTriggers.FALL_AFTER_EXPLOSION.trigger(p, from, cause);
          }
        }
      }
      case "killed_by_arrow" -> {
        var victims = new ArrayList<Entity>();
        if (c.has("victims")) for (var v : c.getAsJsonArray("victims")) victims.add(creature(v, at));
        for (int i = c.has("unique_entity_types") ? (int) number(c.get("unique_entity_types")) : random.nextInt(2); i > 0; i--) victims.add(creature((JsonElement) null, at));
        var weapon = random.nextInt(8) == 0 ? null : stack(c.get("fired_from_weapon"));
        row.add("victims", rows(victims));
        if (weapon != null) row.addProperty("item", row(weapon));
        CriteriaTriggers.KILLED_BY_ARROW.trigger(p, victims, weapon);
      }
      case "channeled_lightning" -> {
        var victims = new ArrayList<Entity>();
        for (var v : c.getAsJsonArray("victims")) victims.add(creature(v, at));
        if (random.nextBoolean()) victims.add(creature((JsonElement) null, at));
        row.add("victims", rows(victims));
        CriteriaTriggers.CHANNELED_LIGHTNING.trigger(p, victims);
      }
      case "lightning_strike" -> {
        var near = new ArrayList<Entity>();
        if (random.nextInt(6) != 0) near.add(creature(c.get("bystander"), at));
        if (random.nextBoolean()) near.add(creature((JsonElement) null, at));
        var bolt = raw(Bolt.class);
        var b = entity(c.get("lightning"));
        bolt.fires = random.nextInt(3) == 0 ? 1 : 0;
        place(bolt, at.add(away(b.has("distance") ? b.getAsJsonObject("distance") : new JsonObject())));
        row.add("entity", row(bolt));
        row.add("victims", rows(near));
        CriteriaTriggers.LIGHTNING_STRIKE.trigger(p, bolt, near);
      }
      case "target_hit" -> {
        var projectile = creature(c.get("projectile"), at);
        int strength = (int) number(c.get("signal_strength"));
        row.add("entity", row(projectile));
        row.addProperty("number", strength);
        CriteriaTriggers.TARGET_BLOCK_HIT.trigger(p, projectile, projectile.position(), strength);
      }
      case "player_generates_container_loot" -> {
        var tables = holders(Registries.LOOT_TABLE, null);
        var table = c.has("loot_tables") && most() ? new JsonPrimitive(c.get("loot_tables").getAsString()) : new JsonPrimitive(name(one(tables)));
        row.addProperty("name", table.getAsString());
        CriteriaTriggers.GENERATE_LOOT.trigger(p, ResourceKey.create(Registries.LOOT_TABLE, Identifier.parse(table.getAsString())));
      }
      case "thrown_item_picked_up_by_entity", "thrown_item_picked_up_by_player", "player_interacted_with_entity", "player_sheared_equipment" -> {
        var stack = stack(item);
        var other = creature(c.get("entity"), at);
        row.addProperty("item", row(stack));
        row.add("entity", row(other));
        switch (trigger) {
          case "thrown_item_picked_up_by_entity" -> CriteriaTriggers.THROWN_ITEM_PICKED_UP_BY_ENTITY.trigger(p, stack, other);
          case "thrown_item_picked_up_by_player" -> CriteriaTriggers.THROWN_ITEM_PICKED_UP_BY_PLAYER.trigger(p, stack, other);
          case "player_interacted_with_entity" -> CriteriaTriggers.PLAYER_INTERACTED_WITH_ENTITY.trigger(p, stack, other);
          default -> CriteriaTriggers.PLAYER_SHEARED_EQUIPMENT.trigger(p, stack, other);
        }
      }
      default -> throw new AssertionError(trigger);
    }
    row.addProperty("trigger", trigger);
    row.add("player", row(p));
    row.addProperty("dimension", name(dimension));
    row.addProperty("biome", name(biome));
    if (structure != null) row.addProperty("structure", name(structure));
    var there = new JsonArray();
    blocks.forEach((pos, state) -> {
      var b = new JsonArray();
      for (int n : new int[] {pos.getX(), pos.getY(), pos.getZ(), Block.getId(state)}) b.add(n);
      there.add(b);
    });
    row.add("world", there);
    var awarded = new JsonArray();
    tracker.awarded.forEach(awarded::add);
    row.add("awarded", awarded);
    return row;
  }

  static JsonArray events(Path folder) throws Exception {
    random = new Random(26);
    players.clear();
    var p = player("Alice", 1);
    var tracker = new Tracker(folder.resolve("none.json"), p);
    tracker.awarded.clear();
    p.advancements = tracker;
    var criteria = new TreeMap<String, List<JsonObject>>();
    for (var holder : AdvancementsOracle.sorted(manager)) {
      var data = Advancement.CODEC.encodeStart(ops, holder.value()).getOrThrow().getAsJsonObject();
      for (var e : new TreeMap<>(data.getAsJsonObject("criteria").asMap()).values()) {
        var c = e.getAsJsonObject();
        criteria.computeIfAbsent(c.get("trigger").getAsString().replace("minecraft:", ""), k -> new ArrayList<>()).add(c.has("conditions") ? c.getAsJsonObject("conditions") : new JsonObject());
      }
    }
    var rows = new JsonArray();
    for (var e : criteria.entrySet()) {
      if (e.getKey().equals("impossible")) continue;
      // Every criterion of a trigger with few, a sample of the inventory's and recipes'.
      int n = Math.max(60, Math.min(600, e.getValue().size() * 8));
      for (int i = 0; i < n; i++) {
        var list = e.getValue();
        rows.add(happen(p, tracker, e.getKey(), n >= list.size() * 8 ? list.get(i % list.size()) : one(list)));
      }
    }
    return rows;
  }

  public static void main(String[] args) throws Exception {
    manager = AdvancementsOracle.manager();
    lookup = AdvancementsOracle.lookup;
    dimension = Level.OVERWORLD;
    ops = lookup.createSerializationContext(JsonOps.INSTANCE);
    var u = sun.misc.Unsafe.class.getDeclaredField("theUnsafe");
    u.setAccessible(true);
    unsafe = (sun.misc.Unsafe) u.get(null);
    server = raw(Server.class);
    level = raw(World.class);
    level.board = new ServerScoreboard(server);
    online = raw(Online.class);
    structures = raw(Structures.class);
    rules = new GameRules(FeatureFlags.DEFAULT_FLAGS);
    started = raw(StructureStart.class);
    put(started, StructureStart.class, "pieceContainer", new net.minecraft.world.level.levelgen.structure.pieces.PiecesContainer(List.of(raw(net.minecraft.world.level.levelgen.structure.structures.IglooPieces.IglooPiece.class))));
    var folder = Files.createTempDirectory("advancements");
    var dispatcher = new CommandDispatcher<CommandSourceStack>();
    AdvancementCommands.register(dispatcher);
    dispatcher.setConsumer(ExecutionCommandSource.resultConsumer());
    var all = AdvancementsOracle.sorted(manager);
    var out = new JsonObject();
    out.add("events", events(folder));
    out.add("files", files(folder));
    var sequences = new JsonArray();
    for (long seed = 1; seed <= 12; seed++) sequences.add(sequence(seed, all, dispatcher, folder));
    out.add("sequences", sequences);
    Files.writeString(Path.of(args[0]), new Gson().toJson(out));
    int passed = 0;
    for (var row : out.getAsJsonArray("events")) if (!row.getAsJsonObject().getAsJsonArray("awarded").isEmpty()) passed++;
    System.out.println("PASS: " + sequences.size() + " sequences, " + FILES.length + " files and " + out.getAsJsonArray("events").size() + " events (" + passed + " award) on vanilla's advancements.");
  }
}
