import com.google.gson.*;
import com.mojang.serialization.JsonOps;
import io.netty.buffer.*;
import io.netty.channel.embedded.EmbeddedChannel;
import java.lang.reflect.Proxy;
import java.net.*;
import java.nio.charset.StandardCharsets;
import java.nio.file.*;
import java.util.*;
import net.minecraft.SharedConstants;
import net.minecraft.network.chat.Component;
import net.minecraft.network.protocol.status.ServerStatus;
import net.minecraft.server.*;
import net.minecraft.server.dedicated.*;
import net.minecraft.server.network.LegacyQueryHandler;
import net.minecraft.server.players.NameAndId;
import net.minecraft.server.rcon.thread.QueryThreadGs4;

/**
 * Vanilla's reading of `server.properties`, what the server list shows and the answers to
 * old server lists and to the query protocol (VMC-010h): one JSON object.
 */
public final class ServerSettingsOracle {
  private static final HexFormat HEX = HexFormat.of();
  private static final Random RANDOM = new Random(20260710L);

  public static void main(String[] args) throws Exception {
    org.apache.logging.log4j.core.config.Configurator.setRootLevel(org.apache.logging.log4j.Level.OFF);
    SharedConstants.tryDetectVersion();
    net.minecraft.server.Bootstrap.bootStrap();
    var out = new JsonObject();
    out.add("files", files());
    out.add("status", status());
    out.add("legacy", legacy());
    out.add("addresses", addresses());
    out.add("query", query());
    out.add("welcome", welcome());
    out.add("conduct", conduct());
    Files.writeString(Path.of(args[0]), out.toString());
    System.exit(0);
  }

  private static String pick(String... of) { return of[RANDOM.nextInt(of.length)]; }

  // Files of every setting with values of every kind, written in every way Java reads.
  private static JsonArray files() throws Exception {
    var rows = new JsonArray();
    var names = new TreeSet<>(read(new byte[0], new JsonObject()).stringPropertyNames());
    // Random ones have no vanilla default to compare.
    names.remove("management-server-secret");
    var all = names.toArray(String[]::new);
    for (int i = 0; i < 400; i++) {
      var text = new StringBuilder();
      String end = pick("\n", "\r\n", "\r");
      if (i > 0)
        for (int line = RANDOM.nextInt(60); line >= 0; line--) {
          String name = RANDOM.nextInt(6) == 0 ? pick("a", "b c", "d=e", "é", "!f") : pick(all);
          text.append(pick("", "", " ", "\t")).append(escaped(name, true));
          text.append(pick("=", "=", "=", ":", " ", " = ", "\t:"));
          text.append(escaped(value(name), false));
          switch (RANDOM.nextInt(12)) {
            case 0 -> text.append("\\").append(end).append(pick("", "  ", "\t")).append(pick("x", "1", "# no", ""));
            case 1 -> text.append(end).append(pick("# comment", " ! comment = 1", "", "   ", "#\\"));
            case 2 -> text.append("\\\\");
            default -> {}
          }
          text.append(end);
        }
      if (RANDOM.nextInt(5) == 0) text.append("last").append(pick("", "=", "=1", "=\\", "\\"));
      var row = new JsonObject();
      var bytes = text.toString().getBytes(RANDOM.nextInt(4) == 0 ? StandardCharsets.ISO_8859_1 : StandardCharsets.UTF_8);
      try {
        var properties = read(bytes, row);
        var values = new JsonObject();
        for (var name : new TreeSet<>(properties.stringPropertyNames()))
          if (!name.equals("management-server-secret")) values.addProperty(name, properties.getProperty(name));
        row.add("values", values);
      } catch (RuntimeException refused) {
        // Vanilla's server does not start with such generator settings; ours tells the world's maker.
        i--;
        continue;
      }
      row.addProperty("bytes", HEX.formatHex(bytes));
      rows.add(row);
    }
    return rows;
  }

  private static String value(String name) {
    if (name.equals("generator-settings")) return pick("", "{}");
    return switch (RANDOM.nextInt(6)) {
      case 0 -> pick("true", "TRUE", "false", "False", "yes", "true ", "");
      case 1 -> String.valueOf(RANDOM.nextInt(40) - 8);
      case 2 -> pick("2147483647", "2147483648", "-2147483648", "+7", "0x10", "1.5", "1e3", "007", "-9223372036854775808",
          "9223372036854775807", "9223372036854775808", "-", "+", "1000", "30000000");
      case 3 -> pick("survival", "creative", "Creative", "adventure", "spectator", "peaceful", "easy", "normal", "hard", "HARD");
      case 4 -> pick("A server", "§6Gold é", "a\\b", "tab\there", "  led", "x=y:z", "\uD83D\uDC09 dragon", "ünï", "#1");
      default -> String.valueOf(RANDOM.nextLong());
    };
  }

  private static String escaped(String text, boolean key) {
    var out = new StringBuilder();
    for (int i = 0; i < text.length(); i++) {
      char c = text.charAt(i);
      if (c == '\\') out.append("\\\\");
      else if (c == '\t') out.append("\\t");
      else if (key && (c == ' ' || c == '=' || c == ':') || i == 0 && (c == ' ' || c == '#' || c == '!')) out.append('\\').append(c);
      else if (c > 126 && RANDOM.nextInt(2) == 0 || Character.isSurrogate(c)) out.append(String.format("\\u%04X", (int) c));
      else if (c == '=' && RANDOM.nextInt(2) == 0) out.append("\\=");
      else out.append(c);
    }
    return out.toString();
  }

  // Vanilla puts what it understood back into the properties, each default too.
  private static Properties read(byte[] bytes, JsonObject row) throws Exception {
    var path = Files.createTempFile("server", ".properties");
    try {
      Files.write(path, bytes);
      var raw = net.minecraft.server.dedicated.Settings.loadFromFile(path);
      var seed = raw.getProperty("level-seed", "").strip();
      var settings = DedicatedServerProperties.fromFile(path);
      if (!seed.isEmpty()) row.addProperty("seed", String.valueOf(settings.worldOptions.seed()));
      var field = net.minecraft.server.dedicated.Settings.class.getDeclaredField("properties");
      field.setAccessible(true);
      var asRead = new JsonObject();
      for (var name : new TreeSet<>(raw.stringPropertyNames())) asRead.addProperty(name, raw.getProperty(name));
      row.add("raw", asRead);
      return (Properties) field.get(settings);
    } finally {
      Files.delete(path);
    }
  }

  private static JsonArray status() {
    var rows = new JsonArray();
    for (int i = 0; i < 60; i++) {
      var row = new JsonObject();
      String motd = pick("ValiMC", "§6Gold é", "\"quoted\" \\ {}", "\uD83D\uDC09");
      int max = RANDOM.nextInt(1000), online = RANDOM.nextInt(40);
      var sample = new ArrayList<NameAndId>();
      var players = new JsonArray();
      for (int p = RANDOM.nextInt(4); p > 0; p--) {
        var id = new UUID(RANDOM.nextLong(), RANDOM.nextLong());
        boolean listed = RANDOM.nextInt(3) != 0;
        var player = new JsonObject();
        player.addProperty("uuid", id.toString().replace("-", ""));
        player.addProperty("name", "P" + p);
        player.addProperty("listed", listed);
        players.add(player);
        sample.add(listed ? new NameAndId(id, "P" + p) : anonymous());
      }
      byte[] icon = i % 3 == 0 ? new byte[RANDOM.nextInt(200)] : null;
      if (icon != null) RANDOM.nextBytes(icon);
      boolean signed = RANDOM.nextBoolean();
      String contact = i % 4 == 0 ? "https://example.org/" + i : null;
      var status = new ServerStatus(
          Component.nullToEmpty(motd), Optional.of(new ServerStatus.Players(max, online, sample)),
          Optional.of(ServerStatus.Version.current()),
          Optional.ofNullable(icon).map(ServerStatus.Favicon::new), signed, Optional.ofNullable(contact));
      row.addProperty("motd", motd);
      row.addProperty("max", max);
      row.addProperty("online", online);
      row.add("players", players);
      if (icon != null) row.addProperty("icon", HEX.formatHex(icon));
      row.addProperty("signed", signed);
      if (contact != null) row.addProperty("contact", contact);
      row.add("status", ServerStatus.CODEC.encodeStart(JsonOps.INSTANCE, status).getOrThrow());
      rows.add(row);
    }
    return rows;
  }

  private static NameAndId anonymous() {
    try {
      var field = MinecraftServer.class.getDeclaredField("ANONYMOUS_PLAYER_PROFILE");
      field.setAccessible(true);
      return (NameAndId) field.get(null);
    } catch (ReflectiveOperationException e) {
      throw new IllegalStateException(e);
    }
  }

  private static JsonObject facts(String motd, int online, int max) {
    var facts = new JsonObject();
    facts.addProperty("motd", motd);
    facts.addProperty("online", online);
    facts.addProperty("max", max);
    return facts;
  }

  private static JsonArray legacy() {
    var rows = new JsonArray();
    for (int i = 0; i < 300; i++) {
      String motd = pick("ValiMC", "§6Gold é", "\uD83D\uDC09 dragon", "");
      int online = RANDOM.nextInt(50), max = RANDOM.nextInt(100);
      ByteBuf in = Unpooled.buffer();
      in.writeByte(RANDOM.nextInt(12) == 0 ? 16 : 254);
      if (RANDOM.nextInt(5) != 0) {
        in.writeByte(RANDOM.nextInt(12) == 0 ? 2 : 1);
        if (RANDOM.nextInt(4) != 0) {
          in.writeByte(RANDOM.nextInt(12) == 0 ? 251 : 250);
          text(in, RANDOM.nextInt(12) == 0 ? "MC|PingHosT" : "MC|PingHost");
          ByteBuf body = Unpooled.buffer();
          body.writeByte(pick("73", "78", "74", "72").equals("72") ? 72 : 73 + RANDOM.nextInt(10));
          text(body, pick("localhost", "é.example", "", "a.example?_id=one", "?b=2&_o=c:1"));
          body.writeInt(pick("a", "b", "c").equals("a") ? 65536 : RANDOM.nextInt(65536));
          if (RANDOM.nextInt(10) == 0) body.writeByte(0);
          in.writeShort(body.readableBytes() + (RANDOM.nextInt(12) == 0 ? 1 : 0));
          in.writeBytes(body);
          if (RANDOM.nextInt(12) == 0) in.writerIndex(in.writerIndex() - 1 - RANDOM.nextInt(6));
        }
      }
      var row = facts(motd, online, max);
      row.addProperty("packet", HEX.formatHex(ByteBufUtil.getBytes(in)));
      var channel = new EmbeddedChannel(new LegacyQueryHandler(new ServerInfo() {
        @Override public String getMotd() { return motd; }
        @Override public String getServerVersion() { return SharedConstants.getCurrentVersion().name(); }
        @Override public int getPlayerCount() { return online; }
        @Override public int getMaxPlayers() { return max; }
        @Override public boolean acceptsConnection(net.minecraft.network.Connection connection, net.minecraft.network.ServerConnectionDetails details) {
          row.addProperty("host", details.host().equals("unknown.invalid") ? "" : details.hostForIntentPacket());
          return true;
        }
      }, null));
      channel.writeInbound(in);
      ByteBuf reply = channel.readOutbound();
      if (reply != null) row.addProperty("reply", HEX.formatHex(ByteBufUtil.getBytes(reply)));
      rows.add(row);
    }
    return rows;
  }

  // Which addresses `allowed-connection-ids` lets in.
  private static JsonArray addresses() {
    var rows = new JsonArray();
    for (int i = 0; i < 400; i++) {
      String ids = pick("", "one", "one, two", " two ,,a b", ",", "é");
      String host = pick("play.example", "", "?") + pick("", "?_id=one", "?_id=two&x=1", "?x&_id=a+b", "?_id=a%20b", "?_id=one&_id=two",
          "?_id=%C3%A9", "?_id", "?_id=", "?%5Fid=one", "?_id=one%2", "?_id=one=two", "?y=1?_id=one", "?&&_id=one");
      var properties = new Properties();
      properties.put("allowed-connection-ids", ids);
      var settings = new DedicatedServerProperties(properties);
      boolean accepted;
      try {
        accepted = settings.allowedConnectionIds.isEmpty() || settings.acceptsConnectionId(
            net.minecraft.network.ServerConnectionDetails.fromIntentPacket(host, 25565).properties().get("_id"));
      } catch (IllegalArgumentException unreadable) {
        accepted = false;
      }
      var row = new JsonObject();
      row.addProperty("ids", ids);
      row.addProperty("host", host);
      row.addProperty("accepted", accepted);
      rows.add(row);
    }
    return rows;
  }

  private static void text(ByteBuf out, String text) {
    out.writeShort(text.length());
    out.writeCharSequence(text, StandardCharsets.UTF_16BE);
  }

  // The real thread on a real socket.
  private static JsonObject query() throws Exception {
    int port;
    try (var probe = new DatagramSocket(0, InetAddress.getLoopbackAddress())) { port = probe.getLocalPort(); }
    var properties = new Properties();
    properties.put("query.port", String.valueOf(port));
    var settings = new DedicatedServerProperties(properties);
    var players = new ArrayList<String>(List.of("One", "Two"));
    var server = (ServerInterface) Proxy.newProxyInstance(
        ServerInterface.class.getClassLoader(), new Class<?>[] {ServerInterface.class},
        (proxy, method, arguments) -> switch (method.getName()) {
          case "getProperties" -> settings;
          case "getServerIp" -> "127.0.0.1";
          case "getServerPort" -> 25577;
          case "getServerName", "getMotd" -> "§6Gold é";
          case "getServerVersion" -> SharedConstants.getCurrentVersion().name();
          case "getMaxPlayers" -> 300;
          case "getPlayerCount" -> players.size();
          case "getPlayerNames" -> players.toArray(String[]::new);
          case "getLevelIdName" -> "world";
          case "getPluginNames" -> "";
          default -> throw new IllegalStateException(method.getName());
        });
    var thread = QueryThreadGs4.create(server);
    var last = QueryThreadGs4.class.getDeclaredField("lastRulesResponse");
    last.setAccessible(true);
    var steps = new JsonArray();
    try (var one = new DatagramSocket(0, InetAddress.getLoopbackAddress());
         var two = new DatagramSocket(0, InetAddress.getLoopbackAddress())) {
      var sockets = new DatagramSocket[] {one, two};
      int[] challenges = {0, 0};
      for (int i = 0; i < 90; i++) {
        int who = RANDOM.nextInt(2);
        var step = new JsonObject();
        if (i % 9 == 8) {
          players.add("Player" + i);
          boolean stale = RANDOM.nextBoolean();
          if (!stale) last.set(thread, 0L);
          step.addProperty("later", !stale);
        }
        ByteBuf packet = Unpooled.buffer();
        packet.writeShort(RANDOM.nextInt(15) == 0 ? 0xFEFC : 0xFEFD);
        int kind = RANDOM.nextInt(3);
        packet.writeByte(kind == 0 ? 9 : RANDOM.nextInt(15) == 0 ? 3 : 0);
        packet.writeInt(RANDOM.nextInt() & 0x0F0F0F0F);
        if (kind != 0) packet.writeInt(RANDOM.nextInt(10) == 0 ? 5 : challenges[who]);
        if (kind == 2) packet.writeInt(RANDOM.nextInt());
        byte[] bytes = ByteBufUtil.getBytes(packet);
        sockets[who].send(new DatagramPacket(bytes, bytes.length, InetAddress.getLoopbackAddress(), port));
        sockets[who].setSoTimeout(300);
        step.addProperty("who", who);
        step.addProperty("packet", HEX.formatHex(bytes));
        var names = new JsonArray();
        players.forEach(names::add);
        step.add("players", names);
        try {
          var reply = new DatagramPacket(new byte[4096], 4096);
          sockets[who].receive(reply);
          byte[] body = Arrays.copyOf(reply.getData(), reply.getLength());
          if (body[0] == 9)
            challenges[who] = Integer.parseInt(new String(body, 5, body.length - 6, StandardCharsets.US_ASCII));
          step.addProperty("challenge", challenges[who]);
          step.addProperty("reply", HEX.formatHex(body));
        } catch (SocketTimeoutException silent) {
          step.addProperty("challenge", challenges[who]);
        }
        steps.add(step);
      }
    }
    var out = new JsonObject();
    out.add("steps", steps);
    return out;
  }

  // The resource pack and the link a client is offered for settings of every kind (VMC-054a).
  private static JsonArray welcome() throws Exception {
    var rows = new JsonArray();
    var links = DedicatedServer.class.getDeclaredMethod("createServerLinks", DedicatedServerSettings.class);
    links.setAccessible(true);
    while (rows.size() < 300) {
      var settings = new Properties();
      settings.setProperty("resource-pack", pick("", "https://a.example/pack.zip", "pack é", "http://b.example/"));
      settings.setProperty("resource-pack-id", pick("", "", "5b4d2c1a-0f3e-4d5c-8b7a-69788796a5b4", "1-2-3-4-5", "none"));
      settings.setProperty("resource-pack-sha1", pick("", "da39a3ee5e6b4b0d3255bfef95601890afd80709", "DA39", "not one"));
      if (RANDOM.nextInt(3) == 0) settings.setProperty("resource-pack-hash", pick("", "00ff", "da39a3ee5e6b4b0d3255bfef95601890afd80709"));
      settings.setProperty("require-resource-pack", pick("true", "false", "yes"));
      settings.setProperty("resource-pack-prompt", pick("", "\"Take it\"", "{\"text\":\"Gold\",\"color\":\"gold\",\"bold\":true}",
          "[\"a\",{\"translate\":\"gui.yes\"}]", "{\"text\":", "plain", "{\"none\":1}", "7", "[]"));
      settings.setProperty("bug-report-link", pick("", "https://a.example/bugs?x=1#y", "HTTP://b.example", "ftp://c.example", "d.example", "https://e e", "mailto:f@g.example"));
      var row = new JsonObject();
      var given = new JsonObject();
      for (var name : new TreeSet<>(settings.stringPropertyNames())) given.addProperty(name, settings.getProperty(name));
      row.add("settings", given);
      var path = Files.createTempFile("server", ".properties");
      try (var writer = Files.newBufferedWriter(path)) { settings.store(writer, null); }
      var read = new DedicatedServerSettings(path);
      Files.delete(path);
      row.addProperty("pack", read.getProperties().serverResourcePackInfo.map(info -> bytes(
          net.minecraft.network.protocol.common.ClientboundResourcePackPushPacket.STREAM_CODEC,
          new net.minecraft.network.protocol.common.ClientboundResourcePackPushPacket(
              info.id(), info.url(), info.hash(), info.isRequired(), Optional.ofNullable(info.prompt())))).orElse(null));
      var link = (ServerLinks) links.invoke(null, read);
      row.addProperty("links", link.isEmpty() ? null : bytes(
          net.minecraft.network.protocol.common.ClientboundServerLinksPacket.STREAM_CODEC,
          new net.minecraft.network.protocol.common.ClientboundServerLinksPacket(link.untrust())));
      rows.add(row);
    }
    return rows;
  }

  private static <T> String bytes(net.minecraft.network.codec.StreamCodec<ByteBuf, T> codec, T packet) {
    var buffer = Unpooled.buffer();
    codec.encode(buffer, packet);
    return HEX.formatHex(ByteBufUtil.getBytes(buffer));
  }

  // A code of conduct as a client gets it.
  private static JsonArray conduct() throws Exception {
    var rows = new JsonArray();
    for (int i = 0; i < 200; i++) {
      var text = new StringBuilder();
      for (int part = RANDOM.nextInt(12); part > 0; part--)
        text.append(pick("Be kind.", "§6", "§K", "§z", "§", "é", " ", "\n", "\r\n", "\r", "\n\n", "\t"));
      var path = Files.createTempFile("conduct", ".txt");
      Files.writeString(path, text);
      var lines = String.join("\n", Files.readAllLines(path, StandardCharsets.UTF_8));
      Files.delete(path);
      var row = new JsonObject();
      row.addProperty("file", text.toString());
      row.addProperty("text", net.minecraft.util.StringUtil.stripColor(lines));
      rows.add(row);
    }
    return rows;
  }
}
