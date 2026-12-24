import com.google.gson.*;
import java.nio.file.*;
import java.util.*;
import net.minecraft.core.*;
import net.minecraft.network.RegistryFriendlyByteBuf;
import net.minecraft.network.protocol.Packet;
import net.minecraft.network.protocol.game.ClientboundTrackedWaypointPacket;
import net.minecraft.resources.*;
import net.minecraft.server.level.*;
import net.minecraft.server.network.ServerGamePacketListenerImpl;
import net.minecraft.server.waypoints.ServerWaypointManager;
import net.minecraft.world.effect.MobEffects;
import net.minecraft.world.entity.*;
import net.minecraft.world.entity.ai.attributes.*;
import net.minecraft.world.entity.player.Player;
import net.minecraft.world.flag.FeatureFlags;
import net.minecraft.world.item.*;
import net.minecraft.world.level.*;
import net.minecraft.world.level.gamerules.*;
import net.minecraft.world.scores.*;
import net.minecraft.world.waypoints.*;

/**
 * The locator bar (VMC-097g), `cases OUT`: two or three players and a mob in two levels, each with
 * vanilla's own `ServerWaypointManager`, that walk, jump far off, sneak, put on heads, turn invisible,
 * change team, icon, ranges, level, view distance and game mode, die, and see the rule turned off and on.
 * After each step, what each connection was sent (`ClientboundTrackedWaypointPacket`).
 *
 * The moves, attributes and connections are vanilla's (`Entity.setPosRaw`, `onAttributeUpdated`,
 * `makeWaypointConnectionWith`); what its server calls around them is repeated here as it does it
 * (`ServerChunkCache.move`, `ServerLevel.EntityCallbacks`, `MinecraftServer.onGameRuleChanged`,
 * `ServerScoreboard`, but for one who is tracked: vanilla shows a spectator who hides when his team
 * changes). A new view distance or game mode is looked at at once, as the next move would.
 */
public class WaypointOracle {
  static sun.misc.Unsafe unsafe;
  static GameRules rules;
  static final Random random = new Random(20261224L);

  static class World extends ServerLevel {
    ServerWaypointManager manager;
    World() { super(null, null, null, null, null, null, false, 0L, List.of(), false); }
    public ServerWaypointManager getWaypointManager() { return manager; }
    public GameRules getGameRules() { return rules; }
  }

  static class Wire extends ServerGamePacketListenerImpl {
    List<Packet<?>> sent;
    Wire() { super(null, null, null, null); }
    public void send(Packet<?> p) { sent.add(p); }
  }

  static class Hero extends ServerPlayer {
    World world; boolean spectates, sneaks; PlayerTeam team;
    int distance; String head; boolean unseen;
    Hero() { super(null, null, null, null); }
    public ServerLevel level() { return world; }
    public GameType gameMode() { return spectates ? GameType.SPECTATOR : GameType.SURVIVAL; }
    public boolean isCrouching() { return sneaks; }
    public PlayerTeam getTeam() { return team; }
  }

  static class Beast extends net.minecraft.world.entity.animal.pig.Pig {
    World world; PlayerTeam team;
    Beast() { super(null, null); }
    public Level level() { return world; }
    public PlayerTeam getTeam() { return team; }
  }

  static void set(Object instance, Class<?> type, String name, Object value) throws Exception {
    var f = type.getDeclaredField(name); f.setAccessible(true); f.set(instance, value);
  }

  static void call(Object instance, Class<?> type, String name) throws Exception {
    var m = type.getDeclaredMethod(name); m.setAccessible(true); m.invoke(instance);
  }

  static World world() throws Exception {
    var w = (World) unsafe.allocateInstance(World.class);
    w.manager = new ServerWaypointManager();
    return w;
  }

  static void stand(LivingEntity e, int id, EntityType<?> type, AttributeSupplier.Builder attributes, World world) throws Exception {
    set(e, Entity.class, "id", id);
    set(e, Entity.class, "uuid", new UUID(97L, id));
    set(e, Entity.class, "type", type);
    set(e, Entity.class, "level", world);
    set(e, Entity.class, "passengers", com.google.common.collect.ImmutableList.of());
    set(e, Entity.class, "firstTick", false);
    set(e, LivingEntity.class, "locatorBarIcon", new Waypoint.Icon());
    set(e, LivingEntity.class, "attributes", new AttributeMap(attributes.build()));
  }

  static void place(Entity e, double[] at) throws Exception {
    NaturalSpawnOracle.place(e, e.getType(), at[0], at[1], at[2]);
    set(e, Entity.class, "chunkPosition", ChunkPos.containing(e.blockPosition()));
  }

  static void look(Hero p) {
    p.setChunkTrackingView(ChunkTrackingView.of(p.chunkPosition(), p.distance));
  }

  static void seen(Hero p) { if (p.isReceivingWaypoints()) p.world.manager.updatePlayer(p); }

  // `ServerLevel.EntityCallbacks.onTrackingStart`, then the fresh attributes' first refresh.
  static void enters(Hero p) throws Exception {
    look(p);
    p.world.manager.addPlayer(p);
    p.getAttribute(Attributes.WAYPOINT_TRANSMIT_RANGE);
    p.getAttribute(Attributes.WAYPOINT_RECEIVE_RANGE);
    call(p, LivingEntity.class, "refreshDirtyAttributes");
  }

  static double[] near(List<LivingEntity> all, LivingEntity self) {
    var other = all.get(random.nextInt(all.size()));
    double[] far = {3, 20, 16 * 6, 16 * 11, 40, 331.99, 332, 332.01, 400, 1000, 250000};
    double d = far[random.nextInt(far.length)] + (random.nextInt(3) == 0 ? 0 : (random.nextDouble() - 0.5) * 30);
    double yaw = random.nextInt(4) == 0 ? random.nextInt(4) * Math.PI / 2 : random.nextDouble() * Math.PI * 2;
    return new double[] {other.getX() + Math.cos(yaw) * d, 64 + random.nextInt(20), other.getZ() + Math.sin(yaw) * d};
  }

  static double[] step(LivingEntity e) {
    double d = random.nextInt(4) == 0 ? 18 : 1.2;
    return new double[] {e.getX() + (random.nextDouble() - 0.5) * 2 * d, e.getY() + (random.nextInt(3) == 0 ? random.nextInt(3) - 1 : 0),
        e.getZ() + (random.nextDouble() - 0.5) * 2 * d};
  }

  static void base(LivingEntity e, Holder<Attribute> attribute, double value) throws Exception {
    e.getAttribute(attribute).setBaseValue(value);
    call(e, LivingEntity.class, "refreshDirtyAttributes");
  }

  static void wear(Hero p, String head) throws Exception {
    for (int turn = 0; turn < 2; turn++) {
      final boolean on = turn == 1;
      if (p.head != null)
        new ItemStack(net.minecraft.core.registries.BuiltInRegistries.ITEM.getValue(Identifier.parse(p.head))).forEachModifier(EquipmentSlot.HEAD, (a, m) -> {
          var own = p.getAttribute(a);
          if (own != null) { if (on) own.addOrUpdateTransientModifier(m); else own.removeModifier(m); }
        });
      if (turn == 0) p.head = head;
    }
    call(p, LivingEntity.class, "refreshDirtyAttributes");
  }

  static PlayerTeam team(int n) {
    TeamColor[] colors = {null, TeamColor.BLACK, TeamColor.GOLD, TeamColor.BLUE};
    if (n == 0) return null;
    var team = new PlayerTeam(new Scoreboard(), "team" + n);
    team.setColor(Optional.ofNullable(colors[n - 1]));
    return team;
  }

  static String hex(ClientboundTrackedWaypointPacket packet) {
    var buffer = new RegistryFriendlyByteBuf(io.netty.buffer.Unpooled.buffer(), RegistryAccess.EMPTY);
    ClientboundTrackedWaypointPacket.STREAM_CODEC.encode(buffer, packet);
    var bytes = new byte[buffer.readableBytes()];
    buffer.readBytes(bytes);
    return HexFormat.of().formatHex(bytes);
  }

  static JsonElement text(String s) { return s == null ? JsonNull.INSTANCE : new JsonPrimitive(s); }

  static JsonObject state(LivingEntity e, List<World> worlds) {
    var o = new JsonObject();
    o.addProperty("id", e.getId());
    var at = new JsonArray(); at.add(e.getX()); at.add(e.getY()); at.add(e.getZ()); o.add("at", at);
    o.addProperty("transmit", e.getAttributeBaseValue(Attributes.WAYPOINT_TRANSMIT_RANGE));
    o.addProperty("range", e.getAttributeValue(Attributes.WAYPOINT_TRANSMIT_RANGE));
    var team = e.getTeam();
    o.add("team", team == null ? JsonNull.INSTANCE : new JsonPrimitive(team.getColor().map(TeamColor::getSerializedName).orElse("")));
    o.addProperty("style", e.waypointIcon().style.identifier().toString());
    o.add("color", e.waypointIcon().color.map(c -> (JsonElement) new JsonPrimitive(c)).orElse(JsonNull.INSTANCE));
    var riders = new JsonArray(); for (var r : e.getPassengers()) riders.add(r.getId()); o.add("riders", riders);
    if (e instanceof Hero p) {
      o.addProperty("level", worlds.indexOf(p.world));
      o.addProperty("receive", e.getAttributeBaseValue(Attributes.WAYPOINT_RECEIVE_RANGE));
      o.addProperty("spectator", p.spectates); o.addProperty("sneaks", p.sneaks); o.addProperty("unseen", p.unseen);
      o.add("head", text(p.head)); o.addProperty("distance", p.distance);
    }
    return o;
  }

  static String act(LivingEntity e, List<LivingEntity> all, List<World> worlds) throws Exception {
    var ranges = new double[] {0, 60, 331.99, 332, 500, 6.0E7};
    var styles = List.of("minecraft:default", "minecraft:bowtie", "pack:other");
    int what = random.nextInt(24);
    if (what < 9) {
      var at = what < 7 ? step(e) : near(all, e);
      e.setPosRaw(at[0], at[1], at[2]);
      if (e instanceof Hero p) { look(p); seen(p); }
      return "move";
    }
    if (what == 9) { base(e, Attributes.WAYPOINT_TRANSMIT_RANGE, ranges[random.nextInt(ranges.length)]); return "transmit"; }
    var manager = e instanceof Hero p ? p.world.manager : ((Beast) e).world.manager;
    if (what < 12) {
      // `WaypointCommand.mutateIcon`, which in vanilla also shows one who was not tracked.
      boolean tracked = manager.transmitters().contains(e);
      manager.untrackWaypoint(e);
      if (random.nextBoolean()) e.waypointIcon().style = ResourceKey.create(WaypointStyleAssets.ROOT_ID, Identifier.parse(styles.get(random.nextInt(3))));
      else e.waypointIcon().color = random.nextInt(3) == 0 ? Optional.empty() : Optional.of(random.nextInt());
      if (tracked) manager.trackWaypoint(e);
      return "icon";
    }
    if (what < 14) {
      var team = team(random.nextInt(5));
      if (Objects.equals(team == null ? null : team.getName(), e.getTeam() == null ? null : e.getTeam().getName())) return null;
      if (e instanceof Hero p) { p.team = team; if (manager.transmitters().contains(p)) manager.remakeConnections(p); } else ((Beast) e).team = team;
      return "team";
    }
    if (e instanceof Beast beast) {
      var riders = new ArrayList<Entity>();
      if (beast.getPassengers().isEmpty()) riders.add(all.get(0));
      set(all.get(0), Entity.class, "vehicle", riders.isEmpty() ? null : beast);
      set(beast, Entity.class, "passengers", com.google.common.collect.ImmutableList.copyOf(riders));
      manager.updateWaypoint(beast);
      return "ride";
    }
    var p = (Hero) e;
    switch (what) {
      case 14, 15, 16 -> {
        p.sneaks = !p.sneaks;
        call(p, ServerPlayer.class, "updatePlayerAttributes");
        call(p, LivingEntity.class, "refreshDirtyAttributes");
        return "sneak";
      }
      case 17 -> {
        wear(p, p.head != null ? null : List.of("minecraft:creeper_head", "minecraft:carved_pumpkin", "minecraft:diamond_helmet", "minecraft:player_head").get(random.nextInt(4)));
        return "head";
      }
      case 18 -> {
        p.unseen = !p.unseen;
        if (p.unseen) MobEffects.INVISIBILITY.value().addAttributeModifiers(p.getAttributes(), 0);
        else MobEffects.INVISIBILITY.value().removeAttributeModifiers(p.getAttributes());
        call(p, LivingEntity.class, "refreshDirtyAttributes");
        return "unseen";
      }
      case 19 -> { base(p, Attributes.WAYPOINT_RECEIVE_RANGE, ranges[random.nextInt(ranges.length)]); return "receive"; }
      case 20 -> { p.distance = 2 + random.nextInt(random.nextInt(4) == 0 ? 31 : 11); look(p); seen(p); return "distance"; }
      case 21 -> {
        p.spectates = !p.spectates;
        if (p.isTransmittingWaypoint()) manager.updateWaypoint(p);
        seen(p);
        return "spectator";
      }
      default -> {
        if (!p.isReceivingWaypoints()) return null;
        manager.removePlayer(p);
        if (what == 22) { p.world = worlds.get(1 - worlds.indexOf(p.world)); set(p, Entity.class, "level", p.world); }
        place(p, near(all, p));
        enters(p);
        return what == 22 ? "level" : "respawn";
      }
    }
  }

  static JsonObject run(int players, boolean mob) throws Exception {
    rules = new GameRules(FeatureFlags.DEFAULT_FLAGS);
    var worlds = List.of(world(), world());
    var all = new ArrayList<LivingEntity>(); var heroes = new ArrayList<Hero>();
    for (int n = 0; n < players; n++) {
      var p = (Hero) unsafe.allocateInstance(Hero.class);
      stand(p, n + 1, EntityTypes.PLAYER, Player.createAttributes(), worlds.get(0));
      p.world = worlds.get(0); p.distance = 2 + random.nextInt(11);
      var wire = (Wire) unsafe.allocateInstance(Wire.class); wire.sent = new ArrayList<>(); wire.player = p;
      p.connection = wire;
      place(p, new double[] {random.nextInt(60) - 30 + .5, 64, random.nextInt(60) - 30 + .5});
      all.add(p); heroes.add(p);
    }
    if (mob) {
      var b = (Beast) unsafe.allocateInstance(Beast.class);
      stand(b, 9, EntityTypes.PIG, net.minecraft.world.entity.animal.pig.Pig.createAttributes(), worlds.get(0));
      b.world = worlds.get(0);
      place(b, new double[] {8.5, 64, 8.5});
      b.getAttribute(Attributes.WAYPOINT_TRANSMIT_RANGE);
      call(b, LivingEntity.class, "refreshDirtyAttributes");
      all.add(b);
    }
    var steps = new JsonArray();
    for (var p : heroes) { enters(p); steps.add(record("enter", p, true, heroes, worlds)); }
    if (mob) steps.add(record("enter", all.get(players), true, heroes, worlds));
    boolean on = true;
    for (int n = 0; n < 60; n++) {
      if (random.nextInt(20) == 0) {
        on = !on;
        rules.set(GameRules.LOCATOR_BAR, on, null);
        for (var w : worlds) if (!on) w.manager.breakAllConnections();
        if (on) for (var p : heroes) seen(p);
        steps.add(record("rule", null, on, heroes, worlds));
        continue;
      }
      var e = all.get(random.nextInt(all.size()));
      var what = act(e, all, worlds);
      if (what != null) steps.add(record(what, e, on, heroes, worlds));
    }
    var out = new JsonObject();
    out.addProperty("players", players); out.add("steps", steps);
    return out;
  }


  static JsonObject record(String what, LivingEntity e, boolean on, List<Hero> heroes, List<World> worlds) {
    var o = new JsonObject();
    o.addProperty("what", what); o.addProperty("rule", on);
    if (e != null) o.add("of", state(e, worlds));
    var sent = new JsonArray();
    for (var p : heroes) {
      var packets = new JsonArray();
      for (var packet : ((Wire) p.connection).sent) packets.add(hex((ClientboundTrackedWaypointPacket) packet));
      ((Wire) p.connection).sent.clear();
      sent.add(packets);
    }
    o.add("sent", sent);
    return o;
  }

  public static void main(String[] args) throws Exception {
    TrialSpawnerOracle.load();
    unsafe = NaturalSpawnOracle.unsafe;
    var cases = new JsonArray();
    for (int n = 0; n < 400; n++) cases.add(run(2 + n % 2, n % 4 > 1));
    var out = new JsonObject();
    out.addProperty("version", "26.3");
    out.add("cases", cases);
    Files.writeString(Path.of(args[1]), new Gson().toJson(out));
    System.out.println("PASS: " + cases.size() + " rounds of the locator bar");
  }
}
