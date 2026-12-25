import com.google.gson.*;
import io.netty.buffer.ByteBuf;
import io.netty.buffer.Unpooled;
import java.nio.ByteBuffer;
import java.nio.file.*;
import java.security.*;
import java.time.Instant;
import java.util.*;
import net.minecraft.core.registries.Registries;
import net.minecraft.network.FriendlyByteBuf;
import net.minecraft.network.RegistryFriendlyByteBuf;
import net.minecraft.network.chat.*;
import net.minecraft.network.protocol.game.*;
import net.minecraft.resources.ResourceKey;
import net.minecraft.util.*;
import net.minecraft.world.entity.player.ProfilePublicKey;

/**
 * Signed chat parity (VMC-009). Two players with keys of a stand-in for Mojang's and a third
 * who only reads talk through vanilla's own classes: each client's `SignedMessageChain.Encoder`,
 * `LastSeenMessagesTracker` and `MessageSignatureCache`, and the server's `Decoder`,
 * `LastSeenMessagesValidator` and cache for each. Every step is a packet of one client as bytes,
 * what the server made of it (the signatures seen, or why it refused) and the `player_chat`
 * packets it sent. Some packets are damaged; a run ends where vanilla ends the connection.
 */
public final class SignedChatOracle {
  static final HexFormat HEX = HexFormat.of();
  static final Random random = new Random(26_3);
  static net.minecraft.core.RegistryAccess registries;
  static JsonArray rows = new JsonArray();

  static final class Peer {
    final UUID uuid = new UUID(random.nextLong(), random.nextLong());
    final UUID session = new UUID(random.nextLong(), random.nextLong());
    // The client's side.
    SignedMessageChain.Encoder encoder;
    final LastSeenMessagesTracker tracker = new LastSeenMessagesTracker(20);
    final MessageSignatureCache clientCache = MessageSignatureCache.createDefault();
    final ArrayDeque<ClientboundPlayerChatPacket> inbox = new ArrayDeque<>();
    // The server's.
    SignedMessageChain.Decoder decoder;
    final LastSeenMessagesValidator validator = new LastSeenMessagesValidator(20);
    final MessageSignatureCache cache = MessageSignatureCache.createDefault();
    int next;
  }

  static RegistryFriendlyByteBuf buffer() { return new RegistryFriendlyByteBuf(Unpooled.buffer(), registries); }

  static String hex(ByteBuf buffer) {
    byte[] bytes = new byte[buffer.readableBytes()];
    buffer.readBytes(bytes);
    return HEX.formatHex(bytes);
  }

  static KeyPair pair(int bits) throws Exception {
    var generator = KeyPairGenerator.getInstance("RSA");
    generator.initialize(bits);
    return generator.generateKeyPair();
  }

  static ProfilePublicKey.Data certificate(KeyPair services, PublicKey key, UUID uuid, Instant expires) throws Exception {
    byte[] encoded = key.getEncoded();
    var payload = ByteBuffer.allocate(24 + encoded.length).putLong(uuid.getMostSignificantBits())
      .putLong(uuid.getLeastSignificantBits()).putLong(expires.toEpochMilli()).put(encoded);
    var signature = Signature.getInstance("SHA1withRSA");
    signature.initSign(services.getPrivate());
    signature.update(payload.array());
    return new ProfilePublicKey.Data(expires, key, signature.sign());
  }

  /** The client opens a chat session: its packet, and whether the server takes the key. */
  static RemoteChatSession open(JsonArray steps, int who, Peer peer, RemoteChatSession.Data data, SignatureValidator validator) {
    var out = buffer();
    ServerboundChatSessionUpdatePacket.STREAM_CODEC.encode(out, new ServerboundChatSessionUpdatePacket(data));
    var step = new JsonObject();
    step.addProperty("do", "session");
    step.addProperty("who", who);
    step.addProperty("packet", hex(out));
    RemoteChatSession session = null;
    try {
      session = new RemoteChatSession(data.sessionId(), ProfilePublicKey.createValidated(validator, peer.uuid, data.profilePublicKey()));
      step.addProperty("result", "ok");
    } catch (ProfilePublicKey.ValidationException e) {
      step.addProperty("result", key(e.getComponent()));
    }
    steps.add(step);
    return session;
  }

  static String key(Component component) {
    return ((net.minecraft.network.chat.contents.TranslatableContents) component.getContents()).getKey();
  }

  static final String[] WORDS = {"hello", "é", "λόγος", "🐉", "gg", " ", "@a", "\\", "\"", "ok 1.5"};

  static String text() {
    var text = new StringBuilder();
    for (int i = random.nextInt(6); i >= 0; i--) text.append(WORDS[random.nextInt(WORDS.length)]);
    return text.toString();
  }

  /** The chat types, once the registries are there. */
  static final class Types {
    static final List<ResourceKey<ChatType>> ALL = List.of(ChatType.CHAT, ChatType.SAY_COMMAND, ChatType.EMOTE_COMMAND,
      ChatType.MSG_COMMAND_INCOMING, ChatType.MSG_COMMAND_OUTGOING, ChatType.TEAM_MSG_COMMAND_INCOMING, ChatType.TEAM_MSG_COMMAND_OUTGOING);
  }

  /** The client reads some of what it was sent, and shows most of it. */
  static void read(Peer peer) {
    int count = random.nextInt(4) == 0 ? peer.inbox.size() : random.nextInt(3);
    while (count-- > 0 && !peer.inbox.isEmpty()) {
      var packet = peer.inbox.poll();
      var body = packet.body().unpack(peer.clientCache).orElseThrow();
      var signature = packet.signature().orElse(null);
      if (signature == null) continue;
      peer.clientCache.push(body, signature);
      peer.tracker.addPending(signature, random.nextInt(8) != 0);
    }
  }

  static void run(int steps, int damage, KeyPair services, SignatureValidator validator, boolean expired) throws Exception {
    var peers = List.of(new Peer(), new Peer(), new Peer());
    var out = new JsonArray();
    long time = 1_790_000_000_000L + random.nextInt(1000);
    var expires = Instant.parse(expired ? "2020-01-01T00:00:00Z" : "2100-01-01T00:00:00.123Z");
    for (int who = 0; who < 2; who++) {
      var peer = peers.get(who);
      var keys = pair(2048);
      var good = certificate(services, keys.getPublic(), peer.uuid, expires);
      if (damage > 0) {
        var bad = new ProfilePublicKey.Data(expires.plusMillis(1), good.key(), good.keySignature());
        open(out, who, peer, new RemoteChatSession.Data(peer.session, bad), validator);
      }
      var session = open(out, who, peer, new RemoteChatSession.Data(peer.session, good), validator);
      peer.encoder = new SignedMessageChain(peer.uuid, peer.session).encoder(net.minecraft.util.Signer.from(keys.getPrivate(), "SHA256withRSA"));
      peer.decoder = session.createMessageDecoder(peer.uuid);
    }
    for (int i = 0; i < steps; i++) {
      peers.forEach(SignedChatOracle::read);
      int who = random.nextInt(3);
      var peer = peers.get(who);
      var step = new JsonObject();
      step.addProperty("who", who);
      out.add(step);
      if (who == 2 || random.nextInt(8) == 0) {
        int offset = peer.tracker.getAndClearOffset();
        if (random.nextInt(400) < damage) offset += random.nextInt(3) - 1;
        var packet = buffer();
        ServerboundChatAckPacket.STREAM_CODEC.encode(packet, new ServerboundChatAckPacket(offset));
        step.addProperty("do", "ack");
        step.addProperty("packet", hex(packet));
        try {
          peer.validator.applyOffset(offset);
          step.addProperty("result", "ok");
        } catch (LastSeenMessagesValidator.ValidationException e) {
          step.addProperty("result", "invalid");
          break;
        }
        continue;
      }
      var last = peer.tracker.generateAndApplyUpdate();
      time += random.nextInt(3000);
      var body = new SignedMessageBody(text(), Instant.ofEpochMilli(time), random.nextLong(), last.lastSeen());
      var signature = Optional.ofNullable(peer.encoder.pack(body));
      var sent = body;
      var update = last.update();
      if (random.nextInt(100) < damage) {
        switch (random.nextInt(7)) {
          case 0 -> sent = new SignedMessageBody(body.content() + "!", body.timeStamp(), body.salt(), body.lastSeen());
          case 1 -> sent = new SignedMessageBody(body.content(), body.timeStamp().minusSeconds(3600), body.salt(), body.lastSeen());
          case 2 -> signature = Optional.empty();
          case 3 -> update = new LastSeenMessages.Update(update.offset() + 1, update.acknowledged(), update.checksum());
          case 4 -> update = new LastSeenMessages.Update(update.offset(), update.acknowledged(), (byte) (update.checksum() + 1));
          case 5 -> { var bits = (BitSet) update.acknowledged().clone(); bits.flip(random.nextInt(24)); update = new LastSeenMessages.Update(update.offset(), bits, (byte) 0); }
          // One it never sends: the next does not follow.
          default -> { peer.encoder.pack(body); }
        }
      }
      if (random.nextInt(4) == 0) update = new LastSeenMessages.Update(update.offset(), update.acknowledged(), (byte) 0);
      var packet = buffer();
      ServerboundChatPacket.STREAM_CODEC.encode(packet, new ServerboundChatPacket(sent.content(), sent.timeStamp(), sent.salt(), signature, update));
      step.addProperty("do", "chat");
      step.addProperty("packet", hex(packet));
      LastSeenMessages seen;
      try {
        seen = peer.validator.applyUpdate(update);
      } catch (LastSeenMessagesValidator.ValidationException e) {
        step.addProperty("result", "invalid");
        break;
      }
      var names = new JsonArray();
      seen.entries().forEach(s -> names.add(HEX.formatHex(s.bytes(), 0, 8)));
      step.add("seen", names);
      PlayerChatMessage message;
      try {
        message = peer.decoder.unpack(signature.orElse(null), new SignedMessageBody(sent.content(), sent.timeStamp(), sent.salt(), seen));
        step.addProperty("result", "ok");
      } catch (SignedMessageChain.DecodeException e) {
        step.addProperty("result", key(e.getComponent()));
        // Only the server's word goes on: now and then it says something itself.
        if (random.nextInt(2) == 0) continue;
        message = PlayerChatMessage.unsigned(peer.uuid, sent.content());
        message = new PlayerChatMessage(message.link(), null, new SignedMessageBody(sent.content(), sent.timeStamp(), 0L, LastSeenMessages.EMPTY), null, FilterMask.PASS_THROUGH);
        step.addProperty("unsigned", true);
      }
      if (random.nextInt(4) == 0) {
        var shown = random.nextBoolean() ? sent.content() : text();
        step.addProperty("shown", shown);
        message = message.withUnsignedContent(Component.literal(shown));
      }
      var type = Types.ALL.get(random.nextInt(Types.ALL.size()));
      var bound = new ChatType.Bound(registries.lookupOrThrow(Registries.CHAT_TYPE).getOrThrow(type), Component.literal("P" + who),
        random.nextBoolean() ? Optional.of(Component.literal("to")) : Optional.empty());
      step.addProperty("type", type.identifier().toString());
      step.addProperty("target", bound.targetName().isPresent());
      var packets = new JsonArray();
      for (var receiver : peers) {
        var chat = new ClientboundPlayerChatPacket(receiver.next++, message.link().sender(), message.link().index(),
          Optional.ofNullable(message.signature()), message.signedBody().pack(receiver.cache),
          Optional.ofNullable(message.unsignedContent()), message.filterMask(), bound);
        if (message.signature() != null) {
          receiver.cache.push(message.signedBody(), message.signature());
          receiver.validator.addPending(message.signature());
        }
        var bytes = buffer();
        ClientboundPlayerChatPacket.STREAM_CODEC.encode(bytes, chat);
        packets.add(hex(bytes));
        receiver.inbox.add(chat);
      }
      step.add("packets", packets);
    }
    var row = new JsonObject();
    var uuids = new JsonArray();
    peers.forEach(p -> uuids.add(HEX.toHexDigits(p.uuid.getMostSignificantBits()) + HEX.toHexDigits(p.uuid.getLeastSignificantBits())));
    row.add("uuids", uuids);
    row.add("steps", out);
    rows.add(row);
  }

  public static void main(String[] args) throws Exception {
    TrialSpawnerOracle.load();
    registries = NaturalSpawnOracle.registries;
    var services = pair(4096);
    var validator = SignatureValidator.from(services.getPublic(), "SHA1withRSA");
    // Undamaged and long enough to fill the caches, then damaged ones.
    run(600, 0, services, validator, false);
    for (int i = 0; i < 24; i++) run(120, 4, services, validator, false);
    run(20, 0, services, validator, true);
    var result = new JsonObject();
    result.addProperty("services", HEX.formatHex(services.getPublic().getEncoded()));
    result.add("runs", rows);
    Files.writeString(Path.of(args[0]), result.toString());
    int steps = 0;
    for (var row : rows) steps += row.getAsJsonObject().getAsJsonArray("steps").size();
    System.out.println("PASS: " + rows.size() + " conversations of signed chat, " + steps + " packets.");
  }
}
