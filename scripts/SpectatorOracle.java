import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.*;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.network.PacketProcessor;
import net.minecraft.network.protocol.Packet;
import net.minecraft.network.protocol.game.*;
import net.minecraft.server.level.*;
import net.minecraft.server.network.ServerGamePacketListenerImpl;
import net.minecraft.world.*;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.player.*;
import net.minecraft.world.inventory.*;
import net.minecraft.world.item.ItemStack;
import net.minecraft.world.level.*;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.entity.BlockEntity;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.block.state.properties.BlockStateProperties;
import net.minecraft.world.level.border.WorldBorder;
import net.minecraft.world.phys.*;

/**
 * What vanilla's spectators do (VMC-016b2), `cases OUT`:
 *
 * `uses`: `ServerPlayerGameMode.useItemOn` by a spectator on every block's default state, a lectern
 * with a book, and each with stone on it and before it: the menu `ServerPlayer.openMenu` opened, the
 * message it sent, or neither. `clicks`: `handleSpectatorAction` on entities of every type about the
 * edge of a spectator's reach and of the border, by players of every mode, loaded or not: whether the
 * camera moves. `seen`: `ServerPlayer.broadcastToPlayer` between players of both kinds, with and
 * without another's eyes. `menus`: the entities `Player.interactOn` opens for a spectator.
 */
public class SpectatorOracle {
  static sun.misc.Unsafe unsafe;
  static Server server;
  static net.minecraft.world.item.crafting.RecipeManager recipes;

  static class Server extends net.minecraft.server.dedicated.DedicatedServer {
    PacketProcessor processor;
    Server() { super(null, null, null, null, Optional.empty(), null, null, null, null, null); }
    public PacketProcessor packetProcessor() { return processor; }
    public ServerLevel getLevel(net.minecraft.resources.ResourceKey<Level> key) { return null; }
  }

  static class World extends ServerLevel {
    BlockState state, around; BlockEntity entity; Entity target; WorldBorder border;
    World() { super(null, null, null, null, null, null, false, 0L, List.of(), false); }
    public net.minecraft.server.MinecraftServer getServer() { return server; }
    public BlockState getBlockState(BlockPos p) { return p.equals(BlockPos.ZERO) ? state : around; }
    public BlockEntity getBlockEntity(BlockPos p) { return p.equals(BlockPos.ZERO) ? entity : null; }
    public <T extends BlockEntity> Optional<T> getBlockEntity(BlockPos p, net.minecraft.world.level.block.entity.BlockEntityType<T> t) {
      return entity != null && entity.getType() == t && p.equals(BlockPos.ZERO) ? Optional.of((T) entity) : Optional.empty();
    }
    public <T extends Entity> List<T> getEntitiesOfClass(Class<T> of, AABB box, java.util.function.Predicate<? super T> test) { return List.of(); }
    public net.minecraft.util.RandomSource getRandom() { return net.minecraft.util.RandomSource.create(1L); }
    public net.minecraft.world.flag.FeatureFlagSet enabledFeatures() { return net.minecraft.world.flag.FeatureFlags.DEFAULT_FLAGS; }
    public net.minecraft.resources.ResourceKey<Level> dimension() { return Level.OVERWORLD; }
    public net.minecraft.world.level.storage.LevelData.RespawnData getRespawnData() { return net.minecraft.world.level.storage.LevelData.RespawnData.DEFAULT; }
    public net.minecraft.world.item.crafting.RecipeManager recipeAccess() { return recipes; }
    public RegistryAccess registryAccess() { return NaturalSpawnOracle.registries; }
    public long getGameTime() { return 0; }
    public int getMinY() { return -64; }
    public int getHeight() { return 384; }
    public WorldBorder getWorldBorder() { return border; }
    public Entity getEntityOrPart(int id) { return target; }
  }

  static class Wire extends ServerGamePacketListenerImpl {
    List<Packet<?>> sent; boolean loaded;
    Wire() { super(null, null, null, null); }
    public void send(Packet<?> p) { sent.add(p); }
    public void send(Packet<?> p, io.netty.channel.ChannelFutureListener after) { sent.add(p); }
    public boolean hasClientLoaded() { return loaded; }
  }

  static class Hero extends ServerPlayer {
    World world; GameType mode; Inventory inventory; Entity camera; MenuProvider asked; boolean opens;
    Hero() { super(null, null, null, null); }
    public ServerLevel level() { return world; }
    public GameType gameMode() { return mode; }
    public ItemStack getMainHandItem() { return ItemStack.EMPTY; }
    public ItemStack getOffhandItem() { return ItemStack.EMPTY; }
    public Inventory getInventory() { return inventory; }
    public double entityInteractionRange() { return 3.0; }
    public void resetLastActionTime() {}
    public void setCamera(Entity e) { camera = e; }
    public Entity getCamera() { return camera == null ? this : camera; }
    public OptionalInt openMenu(MenuProvider p) {
      asked = p;
      return opens ? super.openMenu(p) : OptionalInt.empty();
    }
  }

  static void set(Object instance, Class<?> type, String name, Object value) throws Exception {
    var f = type.getDeclaredField(name); f.setAccessible(true); f.set(instance, value);
  }

  static World world() throws Exception {
    var w = (World) unsafe.allocateInstance(World.class);
    w.around = Blocks.AIR.defaultBlockState(); w.state = w.around; w.border = new WorldBorder();
    return w;
  }

  static Hero hero(World world, GameType mode) throws Exception {
    var p = (Hero) unsafe.allocateInstance(Hero.class);
    p.world = world; p.mode = mode; p.inventory = new Inventory(p, new EntityEquipment());
    set(p, Player.class, "inventory", p.inventory);
    set(p, Entity.class, "eyeHeight", 1.62F);
    set(p, ServerPlayer.class, "containerListener", new ContainerListener() {
      public void slotChanged(AbstractContainerMenu m, int slot, ItemStack s) {}
      public void dataChanged(AbstractContainerMenu m, int id, int value) {}
    });
    set(p, ServerPlayer.class, "containerSynchronizer", java.lang.reflect.Proxy.newProxyInstance(ContainerSynchronizer.class.getClassLoader(),
        new Class<?>[] {ContainerSynchronizer.class}, (proxy, method, given) -> method.getName().equals("createSlot") ? RemoteSlot.PLACEHOLDER : null));
    var wire = (Wire) unsafe.allocateInstance(Wire.class);
    wire.sent = new ArrayList<>(); wire.loaded = true; wire.player = p;
    p.connection = wire;
    NaturalSpawnOracle.place(p, EntityTypes.PLAYER, 0.5, 0.0, 0.5);
    return p;
  }

  // ---------------------------------------------------------------- blocks

  static String use(BlockState state, BlockState around, InteractionHand hand) throws Exception {
    var world = world();
    world.state = state; world.around = around;
    if (state.getBlock() instanceof EntityBlock b) {
      world.entity = b.newBlockEntity(BlockPos.ZERO, state);
      if (world.entity != null) world.entity.setLevel(world);
    }
    var p = hero(world, GameType.SPECTATOR);
    p.opens = true;
    var mode = (ServerPlayerGameMode) unsafe.allocateInstance(ServerPlayerGameMode.class);
    set(mode, ServerPlayerGameMode.class, "player", p); set(mode, ServerPlayerGameMode.class, "level", world);
    set(mode, ServerPlayerGameMode.class, "gameModeForPlayer", GameType.SPECTATOR);
    var hit = new BlockHitResult(new Vec3(.5, .5, .5), Direction.UP, BlockPos.ZERO, false);
    var result = mode.useItemOn(p, world, ItemStack.EMPTY, hand, hit);
    for (var packet : ((Wire) p.connection).sent) {
      if (packet instanceof ClientboundOpenScreenPacket open) return BuiltInRegistries.MENU.getKey(open.getType()).toString();
      if (packet instanceof ClientboundSetActionBarTextPacket text) return ((net.minecraft.network.chat.contents.TranslatableContents) text.text().getContents()).getKey();
      if (packet instanceof ClientboundSystemChatPacket text) return ((net.minecraft.network.chat.contents.TranslatableContents) text.content().getContents()).getKey();
    }
    if (result.consumesAction()) throw new IllegalStateException(state + " did something else: " + result);
    return null;
  }

  static JsonArray uses() throws Exception {
    var out = new JsonArray();
    var stone = Blocks.STONE.defaultBlockState();
    var air = Blocks.AIR.defaultBlockState();
    for (var block : BuiltInRegistries.BLOCK) {
      var states = new ArrayList<BlockState>(List.of(block.defaultBlockState()));
      if (block instanceof LecternBlock) states.add(block.defaultBlockState().setValue(BlockStateProperties.HAS_BOOK, true));
      for (var state : states)
        for (var around : List.of(air, stone)) {
          var row = new JsonArray();
          row.add(Block.getId(state)); row.add(around == stone);
          var main = use(state, around, InteractionHand.MAIN_HAND);
          if (!Objects.equals(main, use(state, around, InteractionHand.OFF_HAND))) throw new IllegalStateException("hands differ: " + state);
          if (main == null) row.add(JsonNull.INSTANCE); else row.add(main);
          out.add(row);
        }
    }
    return out;
  }

  // ---------------------------------------------------------------- entities

  /** One entity of each type, whatever of it is missing. */
  static Map<EntityType<?>, Entity> entities() throws Exception {
    var out = new LinkedHashMap<EntityType<?>, Entity>();
    for (var field : EntityTypes.class.getFields()) {
      if (!java.lang.reflect.Modifier.isStatic(field.getModifiers()) || field.getType() != EntityType.class) continue;
      var type = (EntityType<?>) field.get(null);
      Entity made = null;
      try { made = EntityOracle.made(type); } catch (Throwable e) {}
      if (made == null) {
        var of = ((java.lang.reflect.ParameterizedType) field.getGenericType()).getActualTypeArguments()[0];
        var kind = of instanceof Class<?> c ? c : (Class<?>) ((java.lang.reflect.ParameterizedType) of).getRawType();
        if (java.lang.reflect.Modifier.isAbstract(kind.getModifiers())) continue;
        made = (Entity) unsafe.allocateInstance(kind);
        set(made, Entity.class, "type", type);
      }
      out.put(type, made);
    }
    return out;
  }

  static JsonArray clicks(Map<EntityType<?>, Entity> entities, Random random) throws Exception {
    var out = new JsonArray();
    var action = ServerGamePacketListenerImpl.class.getMethod("handleSpectatorAction", ServerboundSpectatorActionPacket.class);
    var types = new ArrayList<>(entities.keySet());
    var modes = GameType.values();
    for (int n = 0; n < 4000; n++) {
      var type = types.get(n % types.size());
      var target = entities.get(type);
      var world = world();
      var p = hero(world, random.nextInt(8) == 0 ? modes[random.nextInt(4)] : GameType.SPECTATOR);
      var wire = (Wire) p.connection;
      wire.loaded = random.nextInt(16) != 0;
      // The nearest corner or face about six blocks from the eyes.
      double w = type.getDimensions().width() / 2.0, h = type.getDimensions().height();
      double yaw = random.nextDouble() * Math.PI * 2, up = (random.nextDouble() - 0.5) * 2;
      double far = random.nextInt(3) == 0 ? random.nextDouble() * 9 : 6 + (random.nextDouble() - 0.5) * 0.05;
      double x = 0.5 + Math.cos(yaw) * Math.cos(up) * far, z = 0.5 + Math.sin(yaw) * Math.cos(up) * far, y = 1.62 + Math.sin(up) * far;
      x += Math.signum(Math.cos(yaw)) * w; z += Math.signum(Math.sin(yaw)) * w;
      if (up < 0) y -= h;
      NaturalSpawnOracle.place(target, type, x, y, z);
      world.target = random.nextInt(32) == 0 ? null : target;
      if (random.nextInt(4) == 0) { world.border.setCenter(0, 0); world.border.setSize(2 * Math.max(1, Math.round(Math.abs(x)) + random.nextInt(3) - 1)); }
      try {
        action.invoke(wire, new ServerboundSpectatorActionPacket(OptionalInt.of(7)));
      } catch (java.lang.reflect.InvocationTargetException e) {
        throw new IllegalStateException("a click on " + type, e.getCause());
      }
      var row = new JsonArray();
      row.add(BuiltInRegistries.ENTITY_TYPE.getKey(type).toString()); row.add(p.mode.getName()); row.add(wire.loaded);
      row.add(world.target != null); row.add(x); row.add(y); row.add(z); row.add(world.border.getSize());
      var box = target.getBoundingBox(); var b = new JsonArray();
      for (double d : new double[] {box.minX, box.minY, box.minZ, box.maxX, box.maxY, box.maxZ}) b.add(d);
      row.add(b); row.add(p.camera != null);
      out.add(row);
    }
    return out;
  }

  static JsonArray seen() throws Exception {
    var out = new JsonArray();
    var world = world();
    for (var viewer : List.of(GameType.SURVIVAL, GameType.SPECTATOR))
      for (var of : List.of(GameType.CREATIVE, GameType.SPECTATOR))
        for (boolean away : new boolean[] {false, true}) {
          if (away && of != GameType.SPECTATOR) continue;
          var v = hero(world, viewer); var p = hero(world, of);
          if (away) p.camera = v;
          var row = new JsonArray();
          row.add(viewer == GameType.SPECTATOR); row.add(of == GameType.SPECTATOR); row.add(away); row.add(p.broadcastToPlayer(v));
          out.add(row);
        }
    return out;
  }

  static JsonArray menus(Map<EntityType<?>, Entity> entities) throws Exception {
    var out = new JsonArray();
    for (var e : entities.entrySet()) {
      var p = hero(world(), GameType.SPECTATOR);
      if (p.interactOn(e.getValue(), InteractionHand.MAIN_HAND, Vec3.ZERO) != InteractionResult.PASS) throw new IllegalStateException();
      if (p.asked != null) out.add(BuiltInRegistries.ENTITY_TYPE.getKey(e.getKey()).toString());
    }
    return out;
  }

  public static void main(String[] args) throws Exception {
    TrialSpawnerOracle.load();
    var f = sun.misc.Unsafe.class.getDeclaredField("theUnsafe"); f.setAccessible(true);
    unsafe = (sun.misc.Unsafe) f.get(null);
    recipes = (net.minecraft.world.item.crafting.RecipeManager) unsafe.allocateInstance(net.minecraft.world.item.crafting.RecipeManager.class);
    set(recipes, net.minecraft.world.item.crafting.RecipeManager.class, "propertySets", Map.of());
    server = (Server) unsafe.allocateInstance(Server.class);
    server.processor = new PacketProcessor(Thread.currentThread());
    var entities = entities();
    var out = new JsonObject();
    out.addProperty("version", "26.3");
    out.add("uses", uses());
    out.add("clicks", clicks(entities, new Random(20261224L)));
    out.add("seen", seen());
    out.add("menus", menus(entities));
    Files.writeString(Path.of(args[1]), new Gson().toJson(out));
    System.out.println("PASS: " + out.getAsJsonArray("uses").size() + " uses, " + out.getAsJsonArray("clicks").size() + " clicks of spectators");
  }
}
