import java.io.*;
import java.net.*;
import java.util.*;
import java.util.zip.*;
import javax.crypto.Cipher;
import javax.crypto.CipherInputStream;
import javax.crypto.CipherOutputStream;
import net.minecraft.util.crypto.*;
import com.mojang.serialization.Lifecycle;
import io.netty.buffer.*;
import net.minecraft.SharedConstants;
import net.minecraft.server.Bootstrap;
import net.minecraft.core.*;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.core.registries.Registries;
import net.minecraft.data.registries.VanillaRegistries;
import net.minecraft.network.*;
import net.minecraft.network.protocol.*;
import net.minecraft.network.protocol.handshake.*;
import net.minecraft.network.protocol.login.*;
import net.minecraft.network.protocol.configuration.*;
import net.minecraft.network.protocol.common.*;
import net.minecraft.network.protocol.game.*;
import net.minecraft.resources.RegistryDataLoader;
import net.minecraft.resources.ResourceKey;
import net.minecraft.server.packs.PackType;
import net.minecraft.server.packs.resources.MultiPackResourceManager;
import net.minecraft.server.packs.repository.ServerPacksSource;
import net.minecraft.tags.TagLoader;
import net.minecraft.tags.TagNetworkSerialization;
import net.minecraft.server.packs.repository.KnownPack;
import net.minecraft.world.InteractionHand;
import net.minecraft.world.item.ItemStack;
import net.minecraft.world.entity.EntityTypes;
import net.minecraft.world.item.Items;
import net.minecraft.world.item.component.CustomData;
import net.minecraft.nbt.CompoundTag;
import net.minecraft.network.HashedStack;
import net.minecraft.world.inventory.ContainerInput;
import it.unimi.dsi.fastutil.ints.Int2ObjectOpenHashMap;
import net.minecraft.core.component.DataComponents;
import net.minecraft.network.chat.Component;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.chunk.*;
import net.minecraft.world.phys.*;
import net.minecraft.commands.CommandBuildContext;
import net.minecraft.world.flag.FeatureFlags;
import net.minecraft.resources.Identifier;
import com.mojang.brigadier.*;
import com.mojang.brigadier.arguments.ArgumentType;
import com.mojang.brigadier.builder.*;
import com.mojang.brigadier.exceptions.CommandSyntaxException;

/** A real TCP client using Mojang's encoders and decoders as an independent oracle. */
public class VanillaOracle implements AutoCloseable {
  static boolean updatesBlock(Object packet, BlockPos position, net.minecraft.world.level.block.state.BlockState expected) {
    if(packet instanceof ClientboundBlockUpdatePacket block)return block.getPos().equals(position)&&block.getBlockState()==expected;
    if(packet instanceof ClientboundSectionBlocksUpdatePacket section){
      boolean[] found={false};section.runUpdates((pos,state)->{if(pos.equals(position)&&state==expected)found[0]=true;});return found[0];
    }
    return false;
  }
  private static RegistryAccess.Frozen registries;
  private static ProtocolInfo<?> gameIn;
  private static ProtocolInfo<?> gameOut;
  private final Socket socket;
  private InputStream input;
  private OutputStream output;
  private boolean encrypted;
  private int threshold = -1;
  private final Map<String, Integer> seen = new TreeMap<>();
  private int chunks;
  /** Whether the chunk both players stand in came: a block changed before that shows in it, not on its own. */
  private boolean home;
  private int playerId;
  private int expectedChunks;
  private static final int VIEW_DISTANCE = 4;
  private ClientboundContainerSetContentPacket initialInventory;
  private final Map<Integer,ItemStack> observedItems = new HashMap<>();

  private VanillaOracle(int port, String name) throws Exception {
    socket = new Socket("127.0.0.1", port);
    socket.setSoTimeout(10000);
    input = socket.getInputStream();
    output = socket.getOutputStream();
    send(HandshakeProtocols.SERVERBOUND, new ClientIntentionPacket(Pin.PROTOCOL, "localhost", port, ClientIntent.LOGIN));
    send(LoginProtocols.SERVERBOUND, new ServerboundHelloPacket(name, UUID.randomUUID()));
    Object login;
    SessionKeys keys = null;
    byte[] signature = null;
    int requested = -1;
    do {
      login = read(LoginProtocols.CLIENTBOUND);
      if (login instanceof ClientboundKeyPacket key) {
        // The client's half of the key exchange, on an offline server that encrypts.
        if (key.shouldAuthenticate()) throw new AssertionError("Unexpected authentication request");
        var exchange = SessionKeyExchange.createClientSide(name, Pin.PROTOCOL, key.salt(), key.shouldAuthenticate());
        keys = exchange.createSessionKeys(new PublicPeerInfo(key.serverKey(), key.serverId()));
        signature = keys.computeIntegrityDigest();
        send(LoginProtocols.SERVERBOUND, new ServerboundKeyPacket(exchange.publicKey(), signature));
      }
      if (login instanceof ClientboundApplyOptionsPacket apply) {
        send(LoginProtocols.SERVERBOUND, ServerboundOptionsAppliedPacket.INSTANCE);
        if (ConnectionOptionsPacket.isEncryption(apply.options())) {
          var side = SessionKeyExchange.DEFAULT_CLIENT_SIDE;
          var ivs = new StreamCryptoUtils.IVGenerator(signature).generatePair();
          input = new CipherInputStream(input, StreamCryptoUtils.getCipher(Cipher.DECRYPT_MODE, keys.inboundStreamKey(side), ivs.serverToClient()));
          output = new CipherOutputStream(output, StreamCryptoUtils.getCipher(Cipher.ENCRYPT_MODE, keys.outboundStreamKey(side), ivs.clientToServer()));
          encrypted = true;
        }
      }
      if (login instanceof ClientboundSetupCompressionPacket compression) requested = compression.compressionThreshold();
    } while (!(login instanceof ClientboundLoginFinishedPacket));
    send(LoginProtocols.SERVERBOUND, ServerboundLoginAcknowledgedPacket.INSTANCE);
    if (ConnectionOptionsPacket.isCompression(((ClientboundLoginFinishedPacket) login).options())) threshold = requested;
    Map<ResourceKey<? extends Registry<?>>, List<RegistrySynchronization.PackedRegistryEntry>> entries = new HashMap<>();
    Map<ResourceKey<? extends Registry<?>>, TagNetworkSerialization.NetworkPayload> tags = new HashMap<>();
    while (true) {
      Object packet = read(ConfigurationProtocols.CLIENTBOUND);
      if (packet instanceof ClientboundSelectKnownPacks packs) {
        if (!packs.knownPacks().equals(List.of(new KnownPack("minecraft", "core", Pin.VERSION)))) throw new AssertionError("Wrong known pack");
        // Like the vanilla client, send its settings; the view distance decides the chunks (VMC-070).
        send(ConfigurationProtocols.SERVERBOUND, new ServerboundClientInformationPacket(new net.minecraft.server.level.ClientInformation(
            "en_us", VIEW_DISTANCE, net.minecraft.world.entity.player.ChatVisiblity.FULL, true, 0x7F,
            net.minecraft.world.entity.HumanoidArm.RIGHT, false, true, net.minecraft.server.level.ParticleStatus.ALL)));
        send(ConfigurationProtocols.SERVERBOUND, new ServerboundSelectKnownPacks(packs.knownPacks()));
      }
      if (packet instanceof ClientboundRegistryDataPacket registry) entries.put(registry.registry(), registry.entries());
      if (packet instanceof ClientboundUpdateTagsPacket update) tags.putAll(update.tags());
      if (packet instanceof ClientboundFinishConfigurationPacket) {
        loadNetworkRegistries(entries, tags);
        send(ConfigurationProtocols.SERVERBOUND, ServerboundFinishConfigurationPacket.INSTANCE);
        break;
      }
    }
    while (expectedChunks == 0 || chunks < expectedChunks) {
      Object packet = readGame();
      if (packet instanceof ClientboundLoginPacket world) {
        // Vanilla tracks the requested distance clamped to 2..the server's (VMC-070).
        int distance = Math.max(2, Math.min(VIEW_DISTANCE, world.chunkRadius()));
        int[] tracked = {0};
        net.minecraft.server.level.ChunkTrackingView.of(new net.minecraft.world.level.ChunkPos(0, 0), distance)
            .forEach(pos -> tracked[0]++);
        expectedChunks = tracked[0];
        if (world.commonPlayerSpawnInfo().gameType() != net.minecraft.world.level.GameType.CREATIVE) throw new AssertionError("Wrong game type");
        if (world.commonPlayerSpawnInfo().dimensionType().value().minY() != -64) throw new AssertionError("Wrong dimension");
      }
    }
    if (seen.getOrDefault("ClientboundRegistryDataPacket", 0) != RegistryDataLoader.SYNCHRONIZED_REGISTRIES.size()) throw new AssertionError("Missing registry");
    if (seen.getOrDefault("ClientboundCommandsPacket", 0) != 1) throw new AssertionError("Missing command graph");
    if (initialInventory == null || initialInventory.containerId() != 0 || initialInventory.items().size() != 46 ||
        initialInventory.items().stream().anyMatch(s -> !s.isEmpty()) || !initialInventory.carriedItem().isEmpty())
      throw new AssertionError("Invalid initial player inventory");
    if (seen.getOrDefault("ClientboundSetHeldSlotPacket", 0) != 1) throw new AssertionError("Missing initial selection");
  }

  /** Exercise the dependency loading that the graphical client's configuration collector performs. */
  @SuppressWarnings({"rawtypes", "unchecked"})
  private static void loadNetworkRegistries(
    Map<ResourceKey<? extends Registry<?>>, List<RegistrySynchronization.PackedRegistryEntry>> entries,
    Map<ResourceKey<? extends Registry<?>>, TagNetworkSerialization.NetworkPayload> tags) {
    var builtin = RegistryAccess.fromRegistryOfRegistries(BuiltInRegistries.REGISTRY);
    List<Registry.PendingTags<?>> pending = new ArrayList<>();
    builtin.registries().forEach(entry -> {
      var payload = tags.get(entry.key());
      if (payload != null) pending.add(((Registry) entry.value()).prepareTagReload(payload.resolve(entry.value())));
    });
    Map<ResourceKey<? extends Registry<?>>, RegistryDataLoader.NetworkedRegistryData> data = new HashMap<>();
    entries.forEach((key, values) -> data.put(key, new RegistryDataLoader.NetworkedRegistryData(
      values, tags.getOrDefault(key, TagNetworkSerialization.NetworkPayload.EMPTY))));
    try (var resources = new MultiPackResourceManager(PackType.SERVER_DATA,
      List.of(ServerPacksSource.createVanillaPackSource().fullResources()))) {
      var dynamic = RegistryDataLoader.load(data, resources,
        TagLoader.buildUpdatedLookups(builtin, pending), RegistryDataLoader.SYNCHRONIZED_REGISTRIES, Runnable::run).join();
      if (dynamic.registries().count() != RegistryDataLoader.SYNCHRONIZED_REGISTRIES.size()) throw new AssertionError("Registry loading incomplete");
    }
    pending.forEach(Registry.PendingTags::apply);
  }

  @SuppressWarnings({"rawtypes", "unchecked"})
  private void send(ProtocolInfo info, Packet packet) throws IOException {
    ByteBuf buffer = Unpooled.buffer();
    try {
      info.codec().encode(buffer, packet);
      byte[] data = new byte[buffer.readableBytes()]; buffer.readBytes(data);
      ByteArrayOutputStream body = new ByteArrayOutputStream();
      if (threshold >= 0) {
        if (data.length >= threshold) {
          writeVarInt(body, data.length);
          try (var deflater = new DeflaterOutputStream(body)) { deflater.write(data); }
        } else { writeVarInt(body, 0); body.write(data); }
      } else body.write(data);
      writeVarInt(output, body.size()); output.write(body.toByteArray()); output.flush();
    } finally { buffer.release(); }
  }
  private Object read(ProtocolInfo<?> info) throws Exception {
    int length = readVarInt(input);
    if (length < 1 || length > 2097152) throw new AssertionError("Invalid frame length");
    // CipherInputStream may block even for a zero-length read. Stop exactly at
    // the frame boundary rather than allowing readNBytes to probe once more.
    byte[] data = new byte[length];
    for (int offset=0; offset<length;) {
      int read=input.read(data,offset,length-offset);
      if(read<0)throw new EOFException();
      offset+=read;
    }
    if (threshold >= 0) {
      var bytes = new ByteArrayInputStream(data);
      int uncompressed = readVarInt(bytes);
      if (uncompressed == 0) data = bytes.readAllBytes();
      else {
        data = new InflaterInputStream(bytes).readAllBytes();
        if (data.length != uncompressed) throw new AssertionError("Bad compressed size");
      }
    }
    ByteBuf buffer = Unpooled.wrappedBuffer(data);
    try {
      Object packet = info.codec().decode(buffer);
      if (buffer.isReadable()) throw new AssertionError("Trailing bytes in " + packet.getClass().getSimpleName() + ": " + buffer.readableBytes());
      seen.merge(packet.getClass().getSimpleName(), 1, Integer::sum);
      return packet;
    } catch (Throwable failure) {
      System.err.println("Frame bytes: " + data.length + "; prefix: " + HexFormat.of().formatHex(Arrays.copyOf(data, Math.min(data.length, 96))));
      throw failure;
    } finally { buffer.release(); }
  }
  private ClientboundSetTimePacket lastTime;
  private int timePacketsSeen;
  private boolean rainInitialized, thunderInitialized;
  private boolean difficultyInitialized;
  private ClientboundPlayerAbilitiesPacket abilities;
  private int abilitiesPackets;
  private ClientboundUpdateAttributesPacket interactionAttributes;
  private ClientboundUpdateAttributesPacket armorAttributes;
  private ClientboundUpdateAttributesPacket movementAttributes;
  private Object readGame() throws Exception {
    Object packet = read(gameIn);
    if (packet instanceof ClientboundAddEntityPacket spawn && spawn.getType()==EntityTypes.ITEM)
      observedItems.put(spawn.getId(),ItemStack.EMPTY);
    if (packet instanceof ClientboundSetEntityDataPacket data && observedItems.containsKey(data.id()))
      for (var value:data.packedItems()) if (value.value() instanceof ItemStack stack)
        observedItems.put(data.id(),stack.copy());
    if (packet instanceof ClientboundRemoveEntitiesPacket removed)
      for (int id:removed.entityIds()) observedItems.remove(id);
    if (packet instanceof ClientboundLoginPacket login) playerId=login.playerId();
    if (packet instanceof ClientboundPlayerAbilitiesPacket current) { abilities=current; abilitiesPackets++; }
    if (packet instanceof ClientboundUpdateAttributesPacket current) {
      if(current.getValues().stream().anyMatch(a->a.attribute().equals(net.minecraft.world.entity.ai.attributes.Attributes.BLOCK_INTERACTION_RANGE)))interactionAttributes=current;
      if(current.getValues().stream().anyMatch(a->a.attribute().equals(net.minecraft.world.entity.ai.attributes.Attributes.ARMOR)))armorAttributes=current;
      if(current.getValues().stream().anyMatch(a->a.attribute().equals(net.minecraft.world.entity.ai.attributes.Attributes.MOVEMENT_SPEED)))movementAttributes=current;
    }
    if (packet instanceof ClientboundChangeDifficultyPacket difficulty) {
      if (difficulty.difficulty()!=net.minecraft.world.Difficulty.EASY || difficulty.locked())
        throw new AssertionError("Unexpected default world difficulty");
      difficultyInitialized=true;
    }
    if (packet instanceof ClientboundSetTimePacket time) {
      if (time.clockUpdates().size()!=2 || time.gameTime()<0) throw new AssertionError("Invalid core clock map");
      for (var state:time.clockUpdates().values())
        if (state.totalTicks()!=time.gameTime() || state.partialTick()!=0f || state.rate()!=1f)
          throw new AssertionError("Default clock differs from actual delivered game ticks");
      if (timePacketsSeen>=2 && time.gameTime()-lastTime.gameTime()!=20)
        throw new AssertionError("Clock synchronization did not advance 20 delivered ticks");
      lastTime=time; timePacketsSeen++;
    }

    if (packet instanceof ClientboundGameEventPacket weather) {
      if (weather.getEvent()==ClientboundGameEventPacket.RAIN_LEVEL_CHANGE || weather.getEvent()==ClientboundGameEventPacket.THUNDER_LEVEL_CHANGE) {
        if (weather.getParam()!=0f) throw new AssertionError("Unexpected fresh-world weather intensity");
        if (weather.getEvent()==ClientboundGameEventPacket.RAIN_LEVEL_CHANGE) rainInitialized=true;
        else thunderInitialized=true;
      }
    }
    if (packet instanceof ClientboundCommandsPacket commands) validateCommands(commands);
    if (packet instanceof ClientboundContainerSetContentPacket inventory && initialInventory == null) initialInventory = inventory;
    if (packet instanceof ClientboundPlayerPositionPacket teleport) {
      var change = teleport.change(); var pos = change.position();
      send(gameOut, new ServerboundAcceptTeleportationPacket(teleport.id(), pos.x, pos.y, pos.z, change.yRot(), change.xRot()));
    }
    if (packet instanceof ClientboundKeepAlivePacket ping) send(gameOut, new ServerboundKeepAlivePacket(ping.getId()));
    if (packet instanceof ClientboundChunkBatchFinishedPacket) send(gameOut, new ServerboundChunkBatchReceivedPacket(8.0f));
    if (packet instanceof ClientboundLevelChunkWithLightPacket chunk) {
      chunks++;
      home |= chunk.x() == 0 && chunk.z() == 0;
      var buffer = chunk.chunkData().getReadBuffer();
      try {
        var factory = PalettedContainerFactory.create(registries);
        for (int sy = -4; sy <= 19; sy++) {
          var section = new LevelChunkSection(factory);
          section.read(buffer);
          int y = sy * 16;
          var expected = y == -64 ? Blocks.BEDROCK : y < 60 ? Blocks.STONE : y < 63 ? Blocks.DIRT : y == 63 ? Blocks.GRASS_BLOCK : Blocks.AIR;
          if (!section.getBlockState(0, 0, 0).is(expected)) throw new AssertionError("Unexpected terrain at " + y);
        }
        if (buffer.isReadable()) throw new AssertionError("Trailing chunk section bytes");
      } finally { buffer.release(); }
    }
    return packet;
  }

  private static void validateCommands(ClientboundCommandsPacket packet) throws Exception {
    var root = packet.getRoot(
      new ClientboundCommandsPacket.NodeBuilder<Object>() {
        public ArgumentBuilder<Object, ?> createLiteral(String name) { return LiteralArgumentBuilder.literal(name); }
        @SuppressWarnings("unchecked")
        public ArgumentBuilder<Object, ?> createArgument(String name, ArgumentType<?> type, net.minecraft.commands.suggestions.CustomSuggestion suggestion) {
          return com.mojang.brigadier.builder.RequiredArgumentBuilder.argument(name, (ArgumentType<Object>) type);
        }
        public ArgumentBuilder<Object, ?> configure(ArgumentBuilder<Object, ?> builder, boolean executable, boolean restricted) {
          if (restricted && builder instanceof LiteralArgumentBuilder<?> literal
              && List.of("help", "spawn", "stats").contains(literal.getLiteral()))
            throw new AssertionError("Public command marked restricted");
          return executable ? builder.executes(context -> 1) : builder;
        }
      });
    // The full graph is CommandTreeOracle's; here the client must rebuild it and run ValiMC's literals.
    var names = root.getChildren().stream().map(n -> n.getName()).toList();
    if (!names.containsAll(List.of("help", "spawn", "stats"))) throw new AssertionError("Wrong command graph: " + names);
    var dispatcher = new CommandDispatcher<Object>(root);
    Object source = new Object();
    for (String name : List.of("help", "spawn", "stats")) {
      if (dispatcher.execute(name, source) != 1) throw new AssertionError("Non-executable command: " + name);
    }
    var suggestions = dispatcher.getCompletionSuggestions(dispatcher.parse("sta", source)).join()
      .getList().stream().map(s -> s.getText()).toList();
    if (!suggestions.equals(List.of("stats"))) throw new AssertionError("Wrong local completion: " + suggestions);
    for (String invalid : List.of("stats extra", "stats ", "stats  ", "STATS", "missing", "stats\t")) {
      try {
        dispatcher.execute(invalid, source);
        throw new AssertionError("Invalid command accepted by graph: " + invalid);
      } catch (CommandSyntaxException expected) { }
    }
  }
  private void await(java.util.function.Predicate<Object> predicate) throws Exception {
    // A loaded host (several sessions' checks at once) can take far longer than an idle one.
    long deadline = System.nanoTime() + 60_000_000_000L;
    int read = 0;
    for (; read < 3000 && System.nanoTime() < deadline; read++) if (predicate.test(readGame())) return;
    throw new AssertionError("Expected packet not received in " + read + " packets");
  }
  private void awaitHome() throws Exception { if (!home) await(p -> home); }
  private int itemCount(ItemStack expected) {
    return observedItems.values().stream().filter(s -> ItemStack.isSameItemSameComponents(s,expected))
      .mapToInt(ItemStack::getCount).sum();
  }
  private void awaitItemCount(ItemStack expected,int total) throws Exception {
    await(p -> itemCount(expected)==total);
  }
  private static int readVarInt(InputStream in) throws IOException {
    int value = 0;
    for (int shift = 0; shift < 35; shift += 7) {
      int b = in.read(); if (b < 0) throw new EOFException();
      value |= (b & 127) << shift;
      if ((b & 128) == 0) return value;
    }
    throw new IOException("Invalid VarInt");
  }
  private static void writeVarInt(OutputStream out, int value) throws IOException {
    do { int b = value & 127; value >>>= 7; out.write(value == 0 ? b : b | 128); } while (value != 0);
  }
  @Override public void close() throws IOException { socket.close(); }

  private static boolean flags(Object packet,int id,int flags) {
    return packet instanceof ClientboundSetEntityDataPacket p && p.id()==id &&
      p.packedItems().stream().anyMatch(v -> v.id()==0 && v.value().equals((byte)flags));
  }
  private double movementValue() {
    if(movementAttributes==null || movementAttributes.getValues().size()!=1)
      throw new AssertionError("Missing player movement attribute");
    var value=movementAttributes.getValues().iterator().next();
    if(!value.attribute().equals(net.minecraft.world.entity.ai.attributes.Attributes.MOVEMENT_SPEED))
      throw new AssertionError("Wrong movement attribute holder");
    var instance=new net.minecraft.world.entity.ai.attributes.AttributeInstance(value.attribute(),v->{});
    instance.setBaseValue(value.base());
    for(var modifier:value.modifiers())instance.addTransientModifier(modifier);
    return instance.getValue();
  }

  private void playerCommand(int declaredId,ServerboundPlayerCommandPacket.Action action) throws Exception {
    var b=new FriendlyByteBuf(Unpooled.buffer());
    try {
      b.writeVarInt(declaredId);b.writeEnum(action);b.writeVarInt(0);
      send(gameOut,ServerboundPlayerCommandPacket.STREAM_CODEC.decode(b));
    } finally {b.release();}
  }

  @SuppressWarnings({"rawtypes", "unchecked"})
  public static void main(String[] args) throws Exception {
    SharedConstants.tryDetectVersion(); Bootstrap.bootStrap();
    var lookup = VanillaRegistries.createWorldLookup();
    List<Registry<?>> all = new ArrayList<>(BuiltInRegistries.REGISTRY.stream().toList());
    for (var data : RegistryDataLoader.SYNCHRONIZED_REGISTRIES) {
      var source = lookup.lookupOrThrow(data.key());
      MappedRegistry mapped = new MappedRegistry(data.key(), Lifecycle.stable());
      source.listElements().sorted(Comparator.comparing(h -> h.key().identifier().toString()))
        .forEach(h -> mapped.register(h.key(), h.value(), RegistrationInfo.BUILT_IN));
      mapped.bindAllTagsToEmpty(); mapped.freeze(); all.add(mapped);
    }
    registries = new RegistryAccess.ImmutableRegistryAccess(all).freeze();
    BuiltInRegistries.DATA_COMPONENT_INITIALIZERS.build(lookup).forEach(p -> p.apply());
    gameIn = GameProtocols.CLIENTBOUND_TEMPLATE.bind(b -> new RegistryFriendlyByteBuf(b, registries));
    gameOut = GameProtocols.SERVERBOUND_TEMPLATE.bind(b -> new RegistryFriendlyByteBuf(b, registries), new GameProtocols.Context() {
      public boolean hasInfiniteMaterials() { return true; }
      public boolean canUseCommandBlocks() { return false; }
    });
    int port = args.length > 0 ? Integer.parseInt(args[0]) : 25565;
    try (var first = new VanillaOracle(port, "OracleOne"); var second = new VanillaOracle(port, "OracleTwo")) {
      boolean expectedEncryption=args.length>1 && args[1].equals("encrypted");
      if (first.encrypted!=expectedEncryption || second.encrypted!=expectedEncryption)
        throw new AssertionError("Transport encryption mode mismatch");
      System.out.println("PASS: actual Mojang TCP login/configuration/play codecs over "+(expectedEncryption?"continuous AES-CFB8":"plaintext")+" transport.");
      first.await(p -> p instanceof ClientboundAddEntityPacket);
      if(first.abilities==null || !first.abilities.canFly() || first.abilities.isFlying() ||
        !first.abilities.canInstabuild() || !first.abilities.isInvulnerable() ||
        first.abilities.getFlyingSpeed()!=0.05f || first.abilities.getWalkingSpeed()!=0.1f)
        throw new AssertionError("Unexpected initial creative abilities");
      int abilityCount=first.abilitiesPackets;
      if(first.interactionAttributes==null || first.interactionAttributes.getValues().size()!=2)
        throw new AssertionError("Missing player interaction attributes");
      for(var a:first.interactionAttributes.getValues()) {
        var instance=new net.minecraft.world.entity.ai.attributes.AttributeInstance(a.attribute(),v -> {});
        instance.setBaseValue(a.base());for(var modifier:a.modifiers())instance.addTransientModifier(modifier);
        if(instance.getValue()!=5.0)throw new AssertionError("Incorrect creative interaction range");
      }
      System.out.println("PASS: native TCP player interaction attribute holders/bases/modifiers initialize both creative ranges to five.");
      // Armor and toughness, and the eight attributes equipment enchantments
      // modify (VMC-037q), each at the player's own value with no gear.
      if(first.armorAttributes==null||first.armorAttributes.getValues().size()!=10)throw new AssertionError("Missing equipped armor attributes");
      var playerDefaults=new net.minecraft.world.entity.ai.attributes.AttributeMap(
        net.minecraft.world.entity.player.Player.createAttributes().build());
      for(var a:first.armorAttributes.getValues()){
        var instance=new net.minecraft.world.entity.ai.attributes.AttributeInstance(a.attribute(),v->{});
        instance.setBaseValue(a.base());for(var modifier:a.modifiers())instance.addTransientModifier(modifier);
        if(instance.getValue()!=playerDefaults.getValue(a.attribute()))throw new AssertionError("Unexpected empty-gear armor attribute "+a.attribute().getRegisteredName());
      }
      System.out.println("PASS: native TCP armor, toughness and enchanted-equipment attribute holders and values initialize empty equipment.");
      double nativeMovementBase = new net.minecraft.world.entity.ai.attributes.AttributeMap(
        net.minecraft.world.entity.player.Player.createAttributes().build()).getValue(
          net.minecraft.world.entity.ai.attributes.Attributes.MOVEMENT_SPEED);
      if(first.movementValue()!=nativeMovementBase)throw new AssertionError("Incorrect initial player movement speed");
      var flightRequest=new net.minecraft.world.entity.player.Abilities();
      for(boolean flying:new boolean[]{true,false}) {
        flightRequest.flying=flying;
        first.send(gameOut,new ServerboundPlayerAbilitiesPacket(flightRequest));
        first.send(gameOut,new ServerboundChatCommandPacket("stats"));
        first.await(p -> p instanceof ClientboundSystemChatPacket c && c.content().getString().contains(" schedulers"));
        if(first.abilitiesPackets!=abilityCount) throw new AssertionError("Flight request unexpectedly echoed");
      }
      System.out.println("PASS: native creative initialization and actual flight requests without ability echoes.");
      first.send(gameOut,new ServerboundPlayerLoadedPacket());
      first.send(gameOut,new ServerboundPlayerInputPacket(new net.minecraft.world.entity.player.Input(false,false,false,false,false,true,true)));
      first.await(p -> flags(p,first.playerId,2));
      second.await(p -> flags(p,first.playerId,2));
      first.playerCommand(second.playerId,ServerboundPlayerCommandPacket.Action.START_SPRINTING);
      first.await(p -> flags(p,first.playerId,10));
      if(first.movementValue()!=nativeMovementBase*(1+0.30000001192092896))
        throw new AssertionError("Missing authoritative sprint movement modifier");
      second.await(p -> flags(p,first.playerId,10));
      first.send(gameOut,new ServerboundPlayerInputPacket(new net.minecraft.world.entity.player.Input(false,false,false,false,false,false,true)));
      first.await(p -> flags(p,first.playerId,8));
      second.await(p -> flags(p,first.playerId,8));
      first.playerCommand(-1,ServerboundPlayerCommandPacket.Action.STOP_SPRINTING);
      first.await(p -> flags(p,first.playerId,0));
      if(first.movementValue()!=nativeMovementBase)throw new AssertionError("Sprint modifier was not removed");
      System.out.println("PASS: native TCP player movement attribute initializes, composes sprint and clears it.");
      second.await(p -> flags(p,first.playerId,0));
      System.out.println("PASS: native player input/command/load codecs and independent Shift/sprint metadata for self and peer.");
      if (first.lastTime==null || second.lastTime==null) throw new AssertionError("Missing initial clock synchronization");
      if (!first.difficultyInitialized || !second.difficultyInitialized) throw new AssertionError("Missing initial difficulty synchronization");
      if (!first.rainInitialized || !first.thunderInitialized || !second.rainInitialized || !second.thunderInitialized)
        throw new AssertionError("Missing initial weather intensity synchronization");
      long initialClockTime=first.lastTime.gameTime();
      first.await(p -> p instanceof ClientboundSetTimePacket t && t.gameTime()>initialClockTime);
      System.out.println("PASS: Mojang decoded initial/periodic registered clocks, all holders and 20-tick cadence.");

      var stone = new ItemStack(Blocks.STONE, 17);
      stone.set(DataComponents.ENCHANTMENT_GLINT_OVERRIDE, true);
      var customData = new CompoundTag(); customData.putString("probe", "ValiMC \u0000😀é");
      stone.set(DataComponents.CUSTOM_DATA, CustomData.of(customData));
      first.send(gameOut, new ServerboundSetCreativeModeSlotPacket(36, stone));
      first.await(p -> p instanceof ClientboundContainerSetSlotPacket s && s.getContainerId() == 0 && s.getSlot() == 36 && ItemStack.matches(s.getItem(), stone));
      var unsupported = stone.copy();
      var unsupportedName = new net.minecraft.nbt.CompoundTag();
      unsupportedName.putString("nbt", "Pos");
      unsupportedName.putString("entity", "@s");
      unsupported.set(DataComponents.CUSTOM_NAME, net.minecraft.network.chat.ComponentSerialization.CODEC
        .parse(net.minecraft.nbt.NbtOps.INSTANCE, unsupportedName).getOrThrow());
      first.send(gameOut, new ServerboundSetCreativeModeSlotPacket(36, unsupported));
      first.await(p -> p instanceof ClientboundContainerSetSlotPacket s && s.getSlot() == 36 && ItemStack.matches(s.getItem(), stone));
      var enchantmentRegistry = registries.lookupOrThrow(Registries.ENCHANTMENT);
      var enchanted = new net.minecraft.world.item.enchantment.ItemEnchantments.Mutable(
        net.minecraft.world.item.enchantment.ItemEnchantments.EMPTY);
      enchanted.set(enchantmentRegistry.getOrThrow(ResourceKey.create(Registries.ENCHANTMENT,
        net.minecraft.resources.Identifier.parse("minecraft:unbreaking"))), 3);
      var enchantedStone = stone.copy(); enchantedStone.set(DataComponents.ENCHANTMENTS, enchanted.toImmutable());
      first.send(gameOut, new ServerboundSetCreativeModeSlotPacket(36, enchantedStone));
      first.await(p -> p instanceof ClientboundContainerSetSlotPacket s && s.getSlot() == 36 && ItemStack.matches(s.getItem(), enchantedStone));
      var stored = new net.minecraft.world.item.enchantment.ItemEnchantments.Mutable(
        net.minecraft.world.item.enchantment.ItemEnchantments.EMPTY);
      stored.set(enchantmentRegistry.getOrThrow(ResourceKey.create(Registries.ENCHANTMENT,
        net.minecraft.resources.Identifier.parse("minecraft:sharpness"))), 5);
      var enchantedBook = new ItemStack(Items.ENCHANTED_BOOK);
      enchantedBook.set(DataComponents.STORED_ENCHANTMENTS, stored.toImmutable());
      first.send(gameOut, new ServerboundSetCreativeModeSlotPacket(13, enchantedBook));
      first.await(p -> p instanceof ClientboundContainerSetSlotPacket s && s.getSlot() == 13 && ItemStack.matches(s.getItem(), enchantedBook));
      first.send(gameOut, new ServerboundSetCreativeModeSlotPacket(13, ItemStack.EMPTY));
      first.await(p -> p instanceof ClientboundContainerSetSlotPacket s && s.getSlot() == 13 && s.getItem().isEmpty());
      first.send(gameOut, new ServerboundSetCreativeModeSlotPacket(36, stone));
      first.await(p -> p instanceof ClientboundContainerSetSlotPacket s && s.getSlot() == 36 && ItemStack.matches(s.getItem(), stone));
      System.out.println("PASS: Mojang negotiated enchantment holder IDs, active Unbreaking III and stored Sharpness V accepted through ordinary creative packets.");
      var hiddenStone = stone.copy();
      hiddenStone.set(DataComponents.TOOLTIP_DISPLAY, net.minecraft.world.item.component.TooltipDisplay.DEFAULT
        .withHidden(DataComponents.CUSTOM_DATA, true).withHidden(DataComponents.ENCHANTMENTS, true));
      first.send(gameOut, new ServerboundSetCreativeModeSlotPacket(13, hiddenStone));
      first.await(p -> p instanceof ClientboundContainerSetSlotPacket s && s.getSlot() == 13 && ItemStack.matches(s.getItem(), hiddenStone));
      first.send(gameOut, new ServerboundSetCreativeModeSlotPacket(13, ItemStack.EMPTY));
      first.await(p -> p instanceof ClientboundContainerSetSlotPacket s && s.getSlot() == 13 && s.getItem().isEmpty());
      System.out.println("PASS: Mojang tooltip component controls retained through ordinary creative packets without deleting underlying data.");
      first.awaitHome(); second.awaitHome();
      first.send(gameOut, new ServerboundUseItemOnPacket(InteractionHand.MAIN_HAND,
        new BlockHitResult(new Vec3(2.5, 64, 0.5), Direction.UP, new BlockPos(2, 63, 0), false), 1));
      first.await(p -> p instanceof ClientboundBlockUpdatePacket b && b.getPos().equals(new BlockPos(2,64,0)) && b.getBlockState().is(Blocks.STONE));
      second.await(p -> updatesBlock(p,new BlockPos(2,64,0),Blocks.STONE.defaultBlockState()));
      first.send(gameOut, new ServerboundPlayerActionPacket(ServerboundPlayerActionPacket.Action.START_DESTROY_BLOCK, new BlockPos(2,64,0), Direction.UP, 2));
      first.await(p -> p instanceof ClientboundBlockUpdatePacket b && b.getPos().equals(new BlockPos(2,64,0)) && b.getBlockState().isAir());
      var eggs = new ItemStack(Items.EGG, 16);
      var planks = new ItemStack(Blocks.OAK_PLANKS, 8);
      first.send(gameOut, new ServerboundSetCreativeModeSlotPacket(9, eggs));
      first.await(p -> p instanceof ClientboundContainerSetSlotPacket s && s.getSlot() == 9 && ItemStack.matches(s.getItem(), eggs));
      first.send(gameOut, new ServerboundSetCreativeModeSlotPacket(44, stone));
      first.await(p -> p instanceof ClientboundContainerSetSlotPacket s && s.getSlot() == 44 && ItemStack.matches(s.getItem(), stone));
      first.send(gameOut, new ServerboundSetCreativeModeSlotPacket(45, planks));
      first.await(p -> p instanceof ClientboundContainerSetSlotPacket s && s.getSlot() == 45 && ItemStack.matches(s.getItem(), planks));
      first.send(gameOut, new ServerboundSetCarriedItemPacket(8));
      first.await(p -> p instanceof ClientboundSetHeldSlotPacket s && s.slot() == 8);
      first.send(gameOut, new ServerboundPlayerActionPacket(ServerboundPlayerActionPacket.Action.SWAP_ITEM_WITH_OFFHAND, BlockPos.ZERO, Direction.DOWN, 0));
      first.await(p -> p instanceof ClientboundContainerSetSlotPacket s && s.getSlot() == 44 && ItemStack.matches(s.getItem(), planks));
      first.await(p -> p instanceof ClientboundContainerSetSlotPacket s && s.getSlot() == 45 && ItemStack.matches(s.getItem(), stone));
      first.send(gameOut, new ServerboundUseItemOnPacket(InteractionHand.OFF_HAND,
        new BlockHitResult(new Vec3(3.5,64,0.5), Direction.UP, new BlockPos(3,63,0), false), 3));
      first.await(p -> p instanceof ClientboundBlockUpdatePacket b && b.getPos().equals(new BlockPos(3,64,0)) && b.getBlockState().is(Blocks.STONE));
      first.send(gameOut, new ServerboundPlayerActionPacket(ServerboundPlayerActionPacket.Action.START_DESTROY_BLOCK, new BlockPos(3,64,0), Direction.UP, 4));
      first.await(p -> p instanceof ClientboundBlockUpdatePacket b && b.getPos().equals(new BlockPos(3,64,0)) && b.getBlockState().isAir());
      var slabs = new ItemStack(Items.OAK_SLAB,11);
      first.send(gameOut,new ServerboundSetCreativeModeSlotPacket(45,slabs));
      first.await(p -> p instanceof ClientboundContainerSetSlotPacket s && s.getSlot()==45 && ItemStack.matches(s.getItem(),slabs));
      var slabPos = new BlockPos(4,64,0);
      var bottom = Blocks.OAK_SLAB.defaultBlockState();
      var doubled = bottom.setValue(net.minecraft.world.level.block.SlabBlock.TYPE,net.minecraft.world.level.block.state.properties.SlabType.DOUBLE);
      first.send(gameOut,new ServerboundUseItemOnPacket(InteractionHand.OFF_HAND,new BlockHitResult(new Vec3(4.5,64,.5),Direction.UP,new BlockPos(4,63,0),false),5));
      first.await(p -> updatesBlock(p,slabPos,bottom));second.await(p -> updatesBlock(p,slabPos,bottom));
      first.send(gameOut,new ServerboundUseItemOnPacket(InteractionHand.OFF_HAND,new BlockHitResult(new Vec3(4.5,64.5,.5),Direction.UP,slabPos,false),6));
      first.await(p -> updatesBlock(p,slabPos,doubled));second.await(p -> updatesBlock(p,slabPos,doubled));
      first.send(gameOut,new ServerboundPlayerActionPacket(ServerboundPlayerActionPacket.Action.START_DESTROY_BLOCK,slabPos,Direction.UP,7));
      first.await(p -> updatesBlock(p,slabPos,Blocks.AIR.defaultBlockState()));
      first.send(gameOut,new ServerboundSetCreativeModeSlotPacket(45,stone));
      first.await(p -> p instanceof ClientboundContainerSetSlotPacket s && s.getSlot()==45 && ItemStack.matches(s.getItem(),stone));
      System.out.println("PASS: native TCP offhand bottom/double slab placement and peer section-update replication; original held stacks restored.");
      var predictions = new Int2ObjectOpenHashMap<HashedStack>();
      predictions.put(9, HashedStack.create(stone, component -> 0x12345678));
      var invented = new ItemStack(Items.DIAMOND, 99);
      invented.remove(DataComponents.ITEM_NAME);
      first.send(gameOut, new ServerboundContainerClickPacket(0, 0, (short)9, (byte)0, ContainerInput.PICKUP,
        predictions, HashedStack.create(invented, component -> 0x12345678)));
      first.await(p -> p instanceof ClientboundContainerSetContentPacket c && c.items().size() == 46 &&
        c.items().get(9).isEmpty() && ItemStack.matches(c.items().get(44), planks) &&
        ItemStack.matches(c.items().get(45), stone) && ItemStack.matches(c.carriedItem(), eggs));
      first.await(p -> p instanceof ClientboundSetCursorItemPacket c && ItemStack.matches(c.contents(), eggs));
      first.send(gameOut, new ServerboundContainerClickPacket(0, 0, (short)9, (byte)1, ContainerInput.PICKUP,
        new Int2ObjectOpenHashMap<>(), HashedStack.EMPTY));
      first.await(p -> p instanceof ClientboundContainerSetContentPacket c && c.items().get(9).getCount() == 1 && c.carriedItem().getCount() == 15);
      first.send(gameOut, new ServerboundContainerClickPacket(0, 0, (short)9, (byte)0, ContainerInput.PICKUP,
        new Int2ObjectOpenHashMap<>(), HashedStack.EMPTY));
      first.await(p -> p instanceof ClientboundContainerSetContentPacket c && ItemStack.matches(c.items().get(9), eggs) && c.carriedItem().isEmpty());
      first.await(p -> p instanceof ClientboundSetCursorItemPacket c && c.contents().isEmpty());
      first.send(gameOut, new ServerboundContainerClickPacket(0, 0, (short)9, (byte)0, ContainerInput.QUICK_MOVE,
        new Int2ObjectOpenHashMap<>(), HashedStack.EMPTY));
      first.await(p -> p instanceof ClientboundContainerSetContentPacket c && c.items().get(9).isEmpty() && ItemStack.matches(c.items().get(37), eggs));
      first.send(gameOut, new ServerboundContainerClickPacket(0, 0, (short)37, (byte)8, ContainerInput.SWAP,
        new Int2ObjectOpenHashMap<>(), HashedStack.EMPTY));
      first.await(p -> p instanceof ClientboundContainerSetContentPacket c && ItemStack.matches(c.items().get(37), planks) && ItemStack.matches(c.items().get(44), eggs));
      first.send(gameOut, new ServerboundContainerClickPacket(0, 0, (short)37, (byte)40, ContainerInput.SWAP,
        new Int2ObjectOpenHashMap<>(), HashedStack.EMPTY));
      first.await(p -> p instanceof ClientboundContainerSetContentPacket c && ItemStack.matches(c.items().get(37), stone) && ItemStack.matches(c.items().get(45), planks));
      first.send(gameOut, new ServerboundContainerClickPacket(0, 0, (short)44, (byte)0, ContainerInput.PICKUP,
        new Int2ObjectOpenHashMap<>(), HashedStack.EMPTY));
      first.await(p -> p instanceof ClientboundContainerSetContentPacket c && ItemStack.matches(c.carriedItem(), eggs));
      first.send(gameOut, new ServerboundContainerClickPacket(0, 0, (short)-999, (byte)0, ContainerInput.QUICK_CRAFT,
        predictions, HashedStack.create(invented, component -> 0x12345678)));
      first.await(p -> p instanceof ClientboundContainerSetContentPacket c && ItemStack.matches(c.carriedItem(), eggs));
      for (short slot : new short[]{9, 10, 11}) {
        first.send(gameOut, new ServerboundContainerClickPacket(0, 0, slot, (byte)1, ContainerInput.QUICK_CRAFT,
          new Int2ObjectOpenHashMap<>(), HashedStack.EMPTY));
        first.await(p -> p instanceof ClientboundContainerSetContentPacket c && ItemStack.matches(c.carriedItem(), eggs));
      }
      first.send(gameOut, new ServerboundContainerClickPacket(0, 0, (short)-999, (byte)2, ContainerInput.QUICK_CRAFT,
        new Int2ObjectOpenHashMap<>(), HashedStack.EMPTY));
      first.await(p -> p instanceof ClientboundContainerSetContentPacket c && c.carriedItem().getCount() == 1 &&
        c.items().get(9).getCount() == 5 && c.items().get(10).getCount() == 5 && c.items().get(11).getCount() == 5 &&
        c.items().get(9).is(Items.EGG) && c.items().get(44).isEmpty());
      first.send(gameOut, new ServerboundContainerClickPacket(0, 0, (short)12, (byte)0, ContainerInput.PICKUP_ALL,
        predictions, HashedStack.create(invented, component -> 0x12345678)));
      first.await(p -> p instanceof ClientboundContainerSetContentPacket c && ItemStack.matches(c.carriedItem(), eggs) &&
        c.items().get(9).isEmpty() && c.items().get(10).isEmpty() && c.items().get(11).isEmpty());
      first.send(gameOut, new ServerboundContainerClickPacket(0, 0, (short)44, (byte)0, ContainerInput.PICKUP,
        new Int2ObjectOpenHashMap<>(), HashedStack.EMPTY));
      first.await(p -> p instanceof ClientboundContainerSetContentPacket c && c.carriedItem().isEmpty() && ItemStack.matches(c.items().get(44), eggs));
      first.send(gameOut, new ServerboundContainerClickPacket(0, 0, (short)44, (byte)2, ContainerInput.CLONE,
        predictions, HashedStack.create(invented, component -> 0x12345678)));
      first.await(p -> p instanceof ClientboundContainerSetContentPacket c && ItemStack.matches(c.carriedItem(), eggs) && ItemStack.matches(c.items().get(44), eggs));
      first.send(gameOut, new ServerboundContainerClickPacket(0, 0, (short)-999, (byte)8, ContainerInput.QUICK_CRAFT,
        predictions, HashedStack.create(invented, component -> 0x12345678)));
      first.await(p -> p instanceof ClientboundContainerSetContentPacket c && ItemStack.matches(c.carriedItem(), eggs));
      for (short slot : new short[]{9, 10}) {
        first.send(gameOut, new ServerboundContainerClickPacket(0, 0, slot, (byte)9, ContainerInput.QUICK_CRAFT,
          new Int2ObjectOpenHashMap<>(), HashedStack.EMPTY));
        first.await(p -> p instanceof ClientboundContainerSetContentPacket c && ItemStack.matches(c.carriedItem(), eggs));
      }
      first.send(gameOut, new ServerboundContainerClickPacket(0, 0, (short)-999, (byte)10, ContainerInput.QUICK_CRAFT,
        new Int2ObjectOpenHashMap<>(), HashedStack.EMPTY));
      first.await(p -> p instanceof ClientboundContainerSetContentPacket c && c.carriedItem().isEmpty() &&
        ItemStack.matches(c.items().get(9), eggs) && ItemStack.matches(c.items().get(10), eggs) && ItemStack.matches(c.items().get(44), eggs));
      first.send(gameOut, new ServerboundContainerClickPacket(0, 0, (short)44, (byte)0, ContainerInput.PICKUP,
        new Int2ObjectOpenHashMap<>(), HashedStack.EMPTY));
      first.await(p -> p instanceof ClientboundContainerSetContentPacket c && ItemStack.matches(c.carriedItem(), eggs) && c.items().get(44).isEmpty());
      first.send(gameOut, new ServerboundContainerClosePacket(99));
      first.await(p -> p instanceof ClientboundContainerSetContentPacket c && c.carriedItem().isEmpty() &&
        ItemStack.matches(c.items().get(38), eggs) && c.items().get(44).isEmpty() &&
        ItemStack.matches(c.items().get(9), eggs) && ItemStack.matches(c.items().get(10), eggs));
      first.send(gameOut, new ServerboundMovePlayerPacket.PosRot(1.5,64,0.5,90,0,true,false));
      // The owner's tracker sends a relative move, or a sync when the ground flag changed.
      second.await(p -> p instanceof ClientboundMoveEntityPacket.PosRot || p instanceof ClientboundEntityPositionSyncPacket);
      first.send(gameOut, new ServerboundChatCommandPacket("stats"));
      first.await(p -> p instanceof ClientboundSystemChatPacket c && c.content().getString().contains("schedulers"));
      first.send(gameOut, new ServerboundSetCreativeModeSlotPacket(44, stone.copyWithCount(7)));
      first.await(p -> p instanceof ClientboundContainerSetSlotPacket s && s.getSlot() == 44 && s.getItem().getCount() == 7);
      first.send(gameOut, new ServerboundSetCarriedItemPacket(8));
      first.await(p -> p instanceof ClientboundSetHeldSlotPacket s && s.slot() == 8);
      first.send(gameOut, new ServerboundPlayerActionPacket(ServerboundPlayerActionPacket.Action.DROP_ITEM, BlockPos.ZERO, Direction.DOWN, 0));
      first.await(p -> p instanceof ClientboundContainerSetContentPacket c && ItemStack.matches(c.items().get(44), stone.copyWithCount(6)));
      second.awaitItemCount(stone,1);
      first.send(gameOut, new ServerboundPlayerActionPacket(ServerboundPlayerActionPacket.Action.DROP_ALL_ITEMS, BlockPos.ZERO, Direction.DOWN, 0));
      first.await(p -> p instanceof ClientboundContainerSetContentPacket c && c.items().get(44).isEmpty());
      // A new drop may merge before this observer's next publication. Validate
      // the whole visible scene rather than requiring its intermediate entity.
      second.awaitItemCount(stone,7);
      first.send(gameOut, new ServerboundPlayerActionPacket(ServerboundPlayerActionPacket.Action.DROP_ITEM, BlockPos.ZERO, Direction.DOWN, 0));
      first.await(p -> p instanceof ClientboundContainerSetContentPacket c && c.items().get(44).isEmpty());
      System.out.println("PASS: Mojang Q/Ctrl+Q action codecs, authoritative depleted inventory, exact patched item metadata and empty-hand correction.");
      first.send(gameOut, new ServerboundSetCreativeModeSlotPacket(9, stone.copyWithCount(7)));
      first.await(p -> p instanceof ClientboundContainerSetSlotPacket s && s.getSlot() == 9 && s.getItem().getCount() == 7);
      first.send(gameOut, new ServerboundContainerClickPacket(0, 32767, (short)9, (byte)0, ContainerInput.THROW,
        predictions, HashedStack.create(invented, component -> 0x12345678)));
      first.await(p -> p instanceof ClientboundContainerSetContentPacket c && ItemStack.matches(c.items().get(9), stone.copyWithCount(6)));
      second.awaitItemCount(stone,8);
      first.send(gameOut, new ServerboundContainerClickPacket(0, 0, (short)9, (byte)0, ContainerInput.PICKUP,
        new Int2ObjectOpenHashMap<>(), HashedStack.EMPTY));
      first.await(p -> p instanceof ClientboundContainerSetContentPacket c && c.items().get(9).isEmpty() && ItemStack.matches(c.carriedItem(), stone.copyWithCount(6)));
      first.send(gameOut, new ServerboundContainerClickPacket(0, 0, (short)45, (byte)1, ContainerInput.THROW,
        new Int2ObjectOpenHashMap<>(), HashedStack.EMPTY));
      first.await(p -> p instanceof ClientboundContainerSetContentPacket c && ItemStack.matches(c.carriedItem(), stone.copyWithCount(6)) && ItemStack.matches(c.items().get(45), planks));
      first.send(gameOut, new ServerboundContainerClickPacket(0, 0, (short)-999, (byte)1, ContainerInput.PICKUP,
        predictions, HashedStack.create(invented, component -> 0x12345678)));
      first.await(p -> p instanceof ClientboundContainerSetContentPacket c && ItemStack.matches(c.carriedItem(), stone.copyWithCount(5)));
      second.awaitItemCount(stone,9);
      first.send(gameOut, new ServerboundContainerClickPacket(0, 0, (short)-999, (byte)0, ContainerInput.QUICK_MOVE,
        new Int2ObjectOpenHashMap<>(), HashedStack.EMPTY));
      first.await(p -> p instanceof ClientboundContainerSetContentPacket c && c.carriedItem().isEmpty());
      second.awaitItemCount(stone,14);
      first.send(gameOut, new ServerboundContainerClickPacket(0, 0, (short)-999, (byte)0, ContainerInput.PICKUP,
        new Int2ObjectOpenHashMap<>(), HashedStack.EMPTY));
      first.await(p -> p instanceof ClientboundContainerSetContentPacket c && c.carriedItem().isEmpty());
      System.out.println("PASS: Mojang ordinary menu THROW and outside cursor drop codecs, forged predictions, depleted inventory/cursor and exact world stack patches.");
      var creativeSource = new ItemStack(Items.EGG,4);
      creativeSource.set(DataComponents.ENCHANTMENT_GLINT_OVERRIDE,true);
      first.send(gameOut,new ServerboundSetCreativeModeSlotPacket(36,creativeSource));
      first.await(p -> p instanceof ClientboundContainerSetSlotPacket s && s.getSlot()==36 && ItemStack.matches(s.getItem(),creativeSource));
      var creativeDrop = creativeSource.copyWithCount(2);
      first.send(gameOut,new ServerboundSetCreativeModeSlotPacket(-32768,creativeDrop));
      first.send(gameOut,new ServerboundSetCreativeModeSlotPacket(36,creativeDrop));
      first.await(p -> p instanceof ClientboundContainerSetSlotPacket s && s.getSlot()==36 && ItemStack.matches(s.getItem(),creativeDrop));
      second.awaitItemCount(creativeDrop,2);
      first.send(gameOut,new ServerboundSetCreativeModeSlotPacket(-1,ItemStack.EMPTY));
      first.await(p -> p instanceof ClientboundContainerSetContentPacket c && ItemStack.matches(c.items().get(36),creativeDrop));
      first.send(gameOut,new ServerboundSetCreativeModeSlotPacket(0,creativeSource));
      first.await(p -> p instanceof ClientboundContainerSetContentPacket c && ItemStack.matches(c.items().get(36),creativeDrop));
      System.out.println("PASS: Mojang creative negative-slot creation codecs, independent paired slot write, exact glint item metadata and empty/invalid-slot correction.");
      for (int slot=9; slot<=44; slot++) {
        first.send(gameOut,new ServerboundSetCreativeModeSlotPacket(slot,stone.copyWithCount(64)));
        final int expectedSlot=slot;
        first.await(p -> p instanceof ClientboundContainerSetSlotPacket s && s.getSlot()==expectedSlot && ItemStack.matches(s.getItem(),stone.copyWithCount(64)));
      }
      first.send(gameOut,new ServerboundSetCreativeModeSlotPacket(44,stone.copyWithCount(63)));
      first.await(p -> p instanceof ClientboundContainerSetSlotPacket s && s.getSlot()==44 && s.getItem().getCount()==63);
      first.send(gameOut,new ServerboundSetCreativeModeSlotPacket(45,stone.copyWithCount(10)));
      first.await(p -> p instanceof ClientboundContainerSetSlotPacket s && s.getSlot()==45 && s.getItem().getCount()==10);
      first.send(gameOut,new ServerboundContainerClickPacket(0,0,(short)45,(byte)0,ContainerInput.PICKUP,new Int2ObjectOpenHashMap<>(),HashedStack.EMPTY));
      first.await(p -> p instanceof ClientboundContainerSetContentPacket c && c.items().get(45).isEmpty() && ItemStack.matches(c.carriedItem(),stone.copyWithCount(10)));
      var grid = new ItemStack[]{new ItemStack(Items.EGG,3),new ItemStack(Items.DIRT,4),new ItemStack(Items.IRON_SWORD),new ItemStack(Items.DIAMOND)};
      grid[2].set(DataComponents.DAMAGE,17);
      for (int i=0; i<4; i++) {
        first.send(gameOut,new ServerboundSetCreativeModeSlotPacket(i+1,grid[i]));
        final int expectedSlot=i+1; final ItemStack expectedStack=grid[i];
        first.await(p -> p instanceof ClientboundContainerSetSlotPacket s && s.getSlot()==expectedSlot && ItemStack.matches(s.getItem(),expectedStack));
      }
      first.send(gameOut,new ServerboundContainerClosePacket(99));
      java.util.function.Predicate<Object> returnedMenu = p -> p instanceof ClientboundContainerSetContentPacket c && c.carriedItem().isEmpty() && c.items().get(1).isEmpty() && c.items().get(2).isEmpty() && c.items().get(3).isEmpty() && c.items().get(4).isEmpty() && ItemStack.matches(c.items().get(44),stone.copyWithCount(64));
      first.await(returnedMenu);
      second.await(p -> second.itemCount(stone)==23 && Arrays.stream(grid).allMatch(s -> second.itemCount(s)==s.getCount()));
      // The close response above and peer drops establish completion. Do not
      // require another unsolicited duplicate before testing a repeated close.
      first.send(gameOut,new ServerboundContainerClosePacket(0));
      first.await(returnedMenu);
      System.out.println("PASS: Mojang connected close partial merge, cleared cursor/grid, exact patched/damaged five-item overflow batch and repeated close contents.");
      first.send(gameOut,new ServerboundSetCreativeModeSlotPacket(36,stone.copyWithCount(1)));
      first.await(p -> p instanceof ClientboundContainerSetSlotPacket s && s.getSlot()==36 && s.getItem().getCount()==1);
      first.send(gameOut,new ServerboundSetCarriedItemPacket(0));
      first.await(p -> p instanceof ClientboundSetHeldSlotPacket s && s.slot()==0);
      first.send(gameOut,new ServerboundUseItemOnPacket(InteractionHand.MAIN_HAND,
        new BlockHitResult(new Vec3(2.5,64,.5),Direction.UP,new BlockPos(2,63,0),false),900));
      first.await(p -> p instanceof ClientboundBlockUpdatePacket b && b.getPos().equals(new BlockPos(2,64,0)) && b.getBlockState().is(Blocks.STONE));
      first.send(gameOut,ServerboundClientTickEndPacket.INSTANCE);
      first.send(gameOut,new ServerboundMovePlayerPacket.Pos(2.1,64,.5,true,false));
      first.await(p -> p instanceof ClientboundPlayerPositionPacket t && t.change().position().equals(new Vec3(1.5,64,.5)));
      first.send(gameOut,ServerboundClientTickEndPacket.INSTANCE);
      first.send(gameOut,new ServerboundMovePlayerPacket.Pos(1001.5,64,.5,true,false));
      first.await(p -> p instanceof ClientboundPlayerPositionPacket t && t.change().position().equals(new Vec3(1.5,64,.5)));
      first.send(gameOut,ServerboundClientTickEndPacket.INSTANCE);
      first.send(gameOut,new ServerboundMovePlayerPacket.Pos(1.5,64,.7,true,false));
      second.await(p -> p instanceof ClientboundMoveEntityPacket || p instanceof ClientboundEntityPositionSyncPacket);
      first.send(gameOut,new ServerboundChatCommandPacket("spawn"));
      first.await(p -> p instanceof ClientboundPlayerPositionPacket t && t.change().position().equals(new Vec3(.5,64,.5)));
      System.out.println("PASS: native TCP forged creative wall entry/large delta corrections, acknowledgment, resumed walking and spawn teleport.");
      // VMC-053d: a command sent without its text signed is disguised chat bound to vanilla's chat types.
      first.send(gameOut,new ServerboundChatCommandPacket("say hello @a"));
      for (var receiver : List.of(first, second))
        receiver.await(p -> p instanceof ClientboundDisguisedChatPacket d
          && d.chatType().decorate(d.message()).getString().equals("[OracleOne] hello OracleOne, OracleTwo")
          || p instanceof ClientboundDisguisedChatPacket e
          && e.chatType().decorate(e.message()).getString().equals("[OracleOne] hello OracleTwo, OracleOne"));
      first.send(gameOut,new ServerboundChatCommandPacket("msg OracleTwo psst"));
      first.await(p -> p instanceof ClientboundDisguisedChatPacket d
        && d.chatType().decorate(d.message()).getString().equals("You whisper to OracleTwo: psst"));
      second.await(p -> p instanceof ClientboundDisguisedChatPacket d
        && d.chatType().decorate(d.message()).getString().equals("OracleOne whispers to you: psst"));
      // The vanilla client sends commands with a message argument as signed commands.
      first.send(gameOut,new net.minecraft.network.protocol.game.ServerboundChatCommandSignedPacket("say signed hello",
        java.time.Instant.now(), 0L, net.minecraft.commands.arguments.ArgumentSignatures.EMPTY,
        new net.minecraft.network.chat.LastSeenMessages.Update(0, new java.util.BitSet(), (byte) 0)));
      // Their text is the player's own message, here without a signature (VMC-009).
      second.await(p -> p instanceof net.minecraft.network.protocol.game.ClientboundPlayerChatPacket d
        && d.signature().isEmpty() && d.unsignedContent().isEmpty()
        && d.chatType().decorate(net.minecraft.network.chat.Component.literal(d.body().content())).getString().equals("[OracleOne] signed hello"));
      System.out.println("PASS: Mojang decodes /say and /msg as disguised chat with vanilla's decorations; signed commands are the player's messages.");
      System.out.println("PASS: Mojang codecs validated compressed login, network registry/tag dependency loading, command graph/local completion, " + first.chunks + " chunks, inventory/selection/hand swaps, authoritative pickup/split/merge/shift/swap/quick-craft/collect/clone/fill with forged predictions, menu-close return, creative scalar stacks/corrections, two-player visibility, movement, block placement/breaking and commands.");
      System.out.println(first.seen);
    }
  }
}
