# Bedrock players

Research of December 29, 2026 into letting Bedrock clients join a ValiMC world beside Java
clients. Nothing of it is built. The revisions read are at the end; upstream code is read for
facts, not copied.

## What it means

Bedrock is another game with its own network protocol, block and item names, physics and
interface. The client is closed and cannot be changed beyond a resource pack, so the server
speaks Bedrock to it. The rules of the world stay ours: whatever the server decides (damage,
redstone, spawning, growth, loot, enchanting) stays vanilla Java for everyone. Only what the
Bedrock client works out for itself differs, and that is the hard part.

## How others do it

| | Geyser (Paper, Fabric, proxies) | Pumpkin | Dragonfly, PowerNukkitX |
|---|---|---|---|
| Approach | A translator that plays a Java client to the server and a Bedrock server to the player | One world, two protocols: game code sends a Java and a Bedrock packet | Bedrock only |
| Accounts | Floodgate, a plugin, lets Bedrock accounts in without a Java account | Checks the Bedrock login itself | Bedrock |
| Movement | Corrects the client's position until a Java server accepts it | Takes the client's position | Own |
| Size | about 145,000 lines of Java, with item, entity and menu tables | about 22,000 lines of protocol and session code, and 750 mentions in 204 other files | |
| State | Mature; the reference for every translation | Marked work in progress | |

- **Geyser** works with any Java server and shows what it costs to stand outside: it keeps its own
  copy of the chunks, entities and menus of every player, turns a Bedrock inventory
  request into simulated Java clicks, and shifts positions to please a server that knows only Java's
  shapes. Its [list of limits](https://geysermc.org/wiki/geyser/current-limitations) is the best
  list of what no approach can fix.
- **Pumpkin** has direct access to the world, so chunks, menus and login need no detour. The price is
  that every feature is sent twice from where it happens. Its open issues are where this goes wrong:
  durability never sent, crafted items vanishing, players stuck in the swimming pose, players
  who cannot move after changing worlds.
- Geyser's and Pumpkin's block, item and sound tables are the same data: Geyser's
  [mappings](https://github.com/GeyserMC/mappings) (MIT) and
  [CloudburstMC/Data](https://github.com/CloudburstMC/Data) (Apache-2.0), read from Mojang's Bedrock server.

## The network

Older guides are out of date. Bedrock left RakNet for **NetherNet** this autumn: the default of
Mojang's own server since 26.50 (September 15), with RakNet deprecated since 26.60 (October 27), whose
clients no longer connect over it according to Geyser. A new server needs NetherNet only.
Mojang [documents it](https://github.com/Mojang/bedrock-protocol-docs/blob/main/additional_docs/NetherNetOnboardingGuide.md):

1. The client asks `GET /v1/join` over HTTP on the server's port, which answers with name, version and
   player count.
2. It posts a WebRTC offer to `/v1/join/{id}`. The offer carries a token signed by Mojang that
   names the player and is bound to the connection's certificate.
3. The server answers with its own signed identity. Over plain HTTP a player confirms that key
   once; over HTTPS nobody is asked. The key must therefore survive restarts and reinstalls.
4. The game runs over UDP through WebRTC (ICE, DTLS, SCTP) in a reliable and an unreliable channel.

One port serves all of it, TCP for the offer and UDP for the game (19132 by custom). It cannot be the
Java port as long as that speaks Java on TCP.

The packets above it are 244, published by Mojang as JSON schemas per version. Five
protocol versions came out between 26.40 and 26.70, the last three about six weeks apart,
and phones and consoles update by themselves. Geyser speaks all five; Pumpkin only the newest. A server that lags
locks its Bedrock players out, so each update is recurring work.

### WebRTC on the BEAM

| Choice | For | Against |
|---|---|---|
| A Rust library without its own I/O (`rtc`, `str0m`, or [`nethernet`](https://github.com/bedrock-crustaceans/nethernet), which is made for this) behind a NIF | Fits our rule: state in a resource owned by the connection, sockets in Elixir, one UDP port for all | Young; `nethernet` is at 0.1 |
| `ex_webrtc` with `ex_sctp` | Elixir processes, maintained | Found no way to share one UDP port; OpenSSL and a second Rust NIF; data channels are its side path |

The first fits better. How much a chunk-heavy join costs is to be measured before choosing.

## Accounts

- Mojang's token gives a verified name and XUID. No Java account is needed.
- Floodgate's convention for the UUID is sixteen hex zeros followed by the XUID, and a `.` before the name, so that no
  Java player can have either. Pumpkin hashes the XUID and has no prefix by default. Following Floodgate keeps ops,
  whitelists and worlds portable with Paper servers.
- Linking a Java and a Bedrock account to one player is a feature of its own, and can come later.
- Bedrock clients cannot sign chat as Java does: their messages go out as unsigned.
- Java clients show only skins that Mojang signed. Geyser uploads Bedrock skins through a
  service of its own; without one, Bedrock players have a default skin on Java screens. The other way
  round works directly.

## Where the mechanics differ

### Decided by the server: Java's rules hold for everyone

Redstone (quasi-connectivity, piston timing), mob spawning and health, damage, enchantments and
anvil costs, farming, potions, loot, structures and world generation need no work: the Bedrock
player is in a Java world. For someone used to Bedrock that is what is new, such as no bone meal on sugar cane, no
potions in cauldrons and no movable chests.

### Decided by the client: needs handling

| Subject | Java | Bedrock client | What to do |
|---|---|---|---|
| Block shapes | Ours | 135 of 1,286 blocks reach more than 2 cm elsewhere: chests, walls, panes, bars, lanterns, candles, bamboo, dripstone, scaffolding, honey, cactus, sea pickles | Check a Bedrock player's moves against Bedrock's shapes |
| Bamboo and dripstone | Shifted by a formula of the position | Shifted by another, unknown one | Leave them out of the check, as Geyser and Hurricane do |
| Physics | | Climbs at 0.2 a tick instead of 0.118; other honey, bed, cobweb and block-below rules; analog sticks | Allow it: Java's own check is about collisions and speed too, not exact motion |
| Movement packets | Position when it changes | Input and position each tick, numbered | Accept the position, correct by teleport. Rewinding corrections are optional |
| Attack cooldown | Shown | Not shown, and players click fast | Java's damage rule holds, or crossplay is unfair; show the charge as Geyser does |
| Shield | Use | Sneak; use in the 27.0 previews | Sneaking raises it, until 27.0 |
| Off-hand | Anything | A few items; anything in the 27.0 previews | Until then, a command to swap |
| Reach and placing | 4.5 blocks | Further, more so on touch; blocks can be placed ahead of the feet | Our own reach check; optionally refuse such bridging |
| Menus | Clicks on slots | Requests such as "take 5 from here to there" and "craft this" | Run them on our menu transactions directly |
| Mining | Client and server time it | Client shows cracks at a speed the server sends | Send our speed |
| Nether roof | Build to 256 | Ends at 128 | A limit; Geyser's way round costs the fog colours |

Mojang is bringing the editions together: shields and the off-hand follow Java in
[27.0](https://minecraft.wiki/w/First_Drop_2027), expected in the first quarter of 2027. Special
code for those two would live for months.

### What the client cannot show

Glowing outlines, clickable chat, more than six banner layers, custom enchantments, custom furnace
times, commands in the middle of being typed, and left versus right click in a menu.
Text, block and item displays, spectral arrows, furnace minecarts and illusioners need a stand-in,
some of them a resource pack that the server sends. None of this stops survival play.

### Translating the world

- All 35,723 Java block states have a Bedrock state; 298 of the 1,286 blocks have another
  name. 1,658 items map to 1,636. Beds, flower pots, skulls, moving pistons and item frames are
  modelled in another way (as a block entity, or a block instead of an entity).
- A chunk keeps the palette idea with another order of blocks and water in a second layer. The client works out light
  itself, so none is sent. The client can cache sections by hash, which saves
  traffic for returning players.
- Bedrock accepts a hash of a block's name and properties as its number, which does not move between versions.

## What fits ValiMC

What a player is sent is made in 66 files, and much of it leaves Rust as finished
Java bytes that all observers share. Pumpkin's way would touch all of that, and every future feature
would be written twice. Geyser's way inside the server would keep a copy of a world we already have.

**Recommended: one edition boundary in the connection, with short cuts where we own the data.**

1. A Bedrock connection process beside `Net.Connection` hosts the same session in the same group. The group
   does not know the difference, but for a few facts of the player such as its shapes.
2. What goes out is translated from the Java packets in one Rust module. What a section sends to all is
   translated once a tick for all Bedrock observers together, and not at all when there are none.
3. Three things skip that path: chunks are encoded from the snapshot, menus act on our
   transactions, and movement goes to the kernel with Bedrock's shapes. These are where Geyser and
   Pumpkin have most of their trouble.
4. The tables are generated from the sources above, with a check that no block, item, entity or sound is
   left without an answer, so a new Java version shows what is missing.

A Java-only server must not become slower; that is an acceptance criterion.

The cheap alternative is Geyser as a separate program in front of ValiMC. It targets 26.4.1, as we
do, and should work without changes, but this is untested. Offline mode or a Java account
for each Bedrock player is needed, since Floodgate is a plugin for other servers. It is worth trying first: as a
stopgap, and as the reference to compare our own with.

## Proposed order

1. **Reference.** Geyser in front of a local server, with a scripted Bedrock client that later tests ours
   ([gophertunnel](https://github.com/Sandertv/gophertunnel) speaks NetherNet).
2. **Joining.** NetherNet, status, login, tables, chunks, walking about and chat. The one
   uncertain part is WebRTC, so it comes first.
3. **Seeing each other.** Entities, players, equipment, sounds, particles, weather and time.
4. **Survival.** Mining, placing, inventory, crafting, containers, combat, death and other worlds.
5. **The rest.** All work blocks, trading, riding, commands, maps, books, boss bars, scoreboards, skins.
6. **Gate.** Real clients on a phone and a computer beside a Java client, and the speed of a Java-only server.

## Testing

- There is no official Bedrock for macOS. The unofficial
  [mcpelauncher](https://github.com/minecraft-linux/mcpelauncher-manifest) runs the Android version and
  lists 26.71 for Apple silicon; whether it joins over NetherNet is not known. A phone, tablet or
  Windows computer is certain.
- By the wiki, consoles cannot type in an address and need a custom DNS or the same network.
- Mojang's Bedrock server runs on x86-64 Linux, for facts of the client's protocol. It cannot be
  decompiled as Java's is, so there are no oracles as exact as ours for Java, and none are needed for rules that stay Java's.

## What is not certain

- The minecraft.net changelogs could not be opened; the dates of NetherNet come from the wiki and Geyser.
- The 135 blocks compare Geyser's table of Java 26.3 shapes with shapes sampled from Mojang's 26.70 server.
  Some differences may come from the sampling.
- The physics differences come from a reading of the 1.21.10 server by the author of Boar and may have changed.
- Nothing here was tried with a client.

## Revisions read

| Source | Revision | Read for |
|---|---|---|
| Mojang/bedrock-protocol-docs | `dce4607` | NetherNet, movement, inventories, packet schemas |
| GeyserMC/Geyser, Floodgate | `1e292fe`, `822957f` | Translation, movement, accounts |
| GeyserMC/mappings, Hurricane | `03224e6`, `7d0d7ba` | Tables; bamboo and dripstone |
| CloudburstMC/Data, Network | `1e0c2ff`, `025864f` | Bedrock's blocks and shapes; NetherNet |
| Pumpkin-MC/Pumpkin | `cfe6444` | The native approach |
| Oryxel/Boar | `ce5bc14` | Physics differences |
| bedrock-crustaceans/nethernet | `1d64603` | NetherNet in Rust |
| elixir-webrtc/ex_webrtc, ex_ice | `eafde62`, `0170098` | WebRTC in Elixir |
