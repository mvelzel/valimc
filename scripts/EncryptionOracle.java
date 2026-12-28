import com.google.gson.*;
import io.netty.buffer.ByteBuf;
import io.netty.buffer.Unpooled;
import java.nio.file.*;
import java.security.KeyFactory;
import java.security.KeyPair;
import java.security.PublicKey;
import java.security.spec.*;
import java.util.*;
import javax.crypto.Cipher;
import net.minecraft.SharedConstants;
import net.minecraft.network.protocol.login.ClientboundKeyPacket;
import net.minecraft.network.protocol.login.ServerboundKeyPacket;
import net.minecraft.util.crypto.*;

/**
 * The login's key exchange, from the client's side with Mojang's own classes. Every case is one
 * login ValiMC served: Mojang's codec decodes its key packet, Mojang's `SessionKeyExchange` derives
 * the client's keys from it and must reach ValiMC's authentication digest and integrity signature,
 * and Mojang's stream ciphers must read what ValiMC wrote (in fragments) and write what it reads.
 * `ARG.native` gets the client's answer as Mojang encodes it.
 */
public class EncryptionOracle {
  static byte[] bytes(JsonObject c, String name) { return HexFormat.of().parseHex(c.get(name).getAsString()); }

  static void same(byte[] mojang, byte[] ours, String what) {
    if (!Arrays.equals(mojang, ours)) throw new AssertionError(what + " differs: " + HexFormat.of().formatHex(mojang) + " / " + HexFormat.of().formatHex(ours));
  }

  /** The X25519 key pair of a raw private key, its public half from the X.509 encoding beside it. */
  static KeyPair pair(byte[] privateKey, byte[] publicKey) throws Exception {
    var factory = KeyFactory.getInstance("XDH");
    return new KeyPair(factory.generatePublic(new X509EncodedKeySpec(publicKey)),
        factory.generatePrivate(new XECPrivateKeySpec(NamedParameterSpec.X25519, privateKey)));
  }

  static byte[] fragments(Cipher cipher, byte[] input) throws Exception {
    var out = new java.io.ByteArrayOutputStream();
    for (int offset = 0; offset < input.length;) {
      int length = Math.min(1 + offset % 19, input.length - offset);
      byte[] chunk = cipher.update(input, offset, length);
      if (chunk != null) out.write(chunk);
      offset += length;
    }
    out.write(cipher.doFinal());
    return out.toByteArray();
  }

  static byte[] encoded(ServerboundKeyPacket packet) {
    ByteBuf buffer = Unpooled.buffer();
    try {
      ServerboundKeyPacket.STREAM_CODEC.encode(buffer, packet);
      byte[] out = new byte[buffer.readableBytes()];
      buffer.readBytes(out);
      return out;
    } finally { buffer.release(); }
  }

  public static void main(String[] args) throws Exception {
    SharedConstants.tryDetectVersion();
    var cases = JsonParser.parseString(Files.readString(Path.of(args[0]))).getAsJsonArray();
    var output = new JsonArray();
    for (var element : cases) {
      var c = element.getAsJsonObject();
      ClientboundKeyPacket key;
      var buffer = Unpooled.wrappedBuffer(bytes(c, "key"));
      try {
        key = ClientboundKeyPacket.STREAM_CODEC.decode(buffer);
        if (buffer.isReadable()) throw new AssertionError("Trailing key packet bytes");
      } finally { buffer.release(); }
      if (key.shouldAuthenticate() != c.get("authenticate").getAsBoolean()) throw new AssertionError("Authentication flag");
      String name = c.get("name").getAsString();
      var pair = pair(bytes(c, "client_private"), bytes(c, "client_public"));
      var info = new SessionCommonInfo(SharedConstants.getProtocolVersion(), key.salt(), key.shouldAuthenticate());
      var keys = new SessionKeyExchange(info, SessionKeyExchange.DEFAULT_CLIENT_SIDE, name, pair)
          .createSessionKeys(new PublicPeerInfo(key.serverKey(), key.serverId()));
      if (!keys.computeKeysAuthenticationDigest().equals(c.get("digest").getAsString())) throw new AssertionError("Authentication digest");
      byte[] signature = keys.computeIntegrityDigest();
      same(signature, bytes(c, "signature"), "Integrity signature");
      var ivs = new StreamCryptoUtils.IVGenerator(signature).generatePair();
      byte[] plain = bytes(c, "plaintext");
      var side = SessionKeyExchange.DEFAULT_CLIENT_SIDE;
      same(fragments(StreamCryptoUtils.getCipher(Cipher.DECRYPT_MODE, keys.inboundStreamKey(side), ivs.serverToClient()),
          bytes(c, "to_client")), plain, "What the server wrote");
      same(StreamCryptoUtils.getCipher(Cipher.ENCRYPT_MODE, keys.outboundStreamKey(side), ivs.clientToServer()).doFinal(plain),
          bytes(c, "to_server"), "What the server reads");
      PublicKey own = pair.getPublic();
      var n = new JsonObject();
      n.addProperty("response", HexFormat.of().formatHex(encoded(new ServerboundKeyPacket(own, signature))));
      output.add(n);
    }
    Files.writeString(Path.of(args[0] + ".native"), new Gson().toJson(output));
    System.out.println("PASS: Mojang's client side agreed with " + cases.size()
        + " key exchanges: packets, authentication digests, signatures and both fragmented streams");
  }
}
