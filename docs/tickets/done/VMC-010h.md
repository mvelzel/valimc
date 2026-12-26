# VMC-010h — The settings of `server.properties`

Status: Done
Milestone: M7
Depends on: VMC-010, VMC-009. Slice 010h of [VMC-098](../VMC-098.md).

An operator who comes from vanilla brings a `server.properties`. ValiMC read none, had
variables for a third of it, and showed a server list without names or an icon.

## 010h1 — The file, the server list and what a client may send

- **`Admin.Properties`** reads the file first of all at the start: `VALIMC_PROPERTIES`, else
  `server.properties` where the server runs. One table holds each setting's name, key, kind and
  variable. A variable goes before the file, the file before ValiMC's own default. The file is
  never written: a server's owner keeps it, and `/whitelist on` and its like are saved in the world.
- A value vanilla does not understand counts as not given, as there, but is named in the log. In
  a variable it stops the start. Beside such a file a new world is vanilla's terrain.
- **`Net.Status`**: message, icon (`server-icon.png` beside the file, else the world's), at most
  twelve names, "Anonymous Player" for who does not want to be listed, built every five seconds;
  `hide-online-players`, `enable-status`; the answers to lists from before Minecraft 1.7.
- **`Net.Query`**: the query protocol over UDP, off by default. At most 4,096 addresses hold a
  challenge, which vanilla does not limit.
- `chat-spam-threshold-seconds`, `command-spam-threshold-seconds`, `rate-limit`, `log-ips`,
  `broadcast-console-to-ops`, `prevent-proxy-connections`; the texts for a client of another version.

Decided: `rate-limit` counts beside ValiMC's own limit of 400 packets a second, past which a client
is read more slowly instead of being disconnected. A setting above that never disconnects anyone.

Result: 4,686 values in 400 files written in every way Java reads, 60 statuses, 300 old
pings and 90 queries to the real query thread are vanilla's (stage `server_settings`).

## 010h2 — What the settings change in the world

- **`gamemode` and `difficulty`**, given, are the world's at every start; without them it keeps its own.
  `force-gamemode` gives them to whoever joins, and `/defaultgamemode` then changes everyone.
- **`spawn-protection`** (`Admin.Protection`, vanilla's `mayInteract` together with the world border):
  breaking, using and placing with vanilla's red line, buckets and bottles, trampling, dousing,
  spawn eggs, what a player's projectile lights or breaks, paintings, frames, cushions, knots and
  armour stands.
- **`allow-flight`** (`Player.Floating`): 80 ticks in the air without falling disconnect, 160 of a boat.
- **`pause-when-empty-seconds`** (`World.TickRate`): the clock and every section stand still until a
  player joins. The owner looks once a second instead of counting ticks. Benchmarks and tests run without.
- `function-permission-level`, `max-chained-neighbor-updates` (in the block engine),
  `max-world-size` (every border's reach), `entity-broadcast-range-percentage` and the packs of a
  world that never chose any.

Decided: with every player an operator (`VALIMC_OPERATORS=*`, the development server) nothing is protected.

## Without effect, with the reason

- `management-server-*`, `text-filtering-*`, `enable-jmx-monitoring`: see [VMC-098](../VMC-098.md).
- `max-tick-time`: vanilla ends itself when a tick takes a minute. Here a stuck owner is
  restarted by its supervisor and the rest plays on.
- `sync-chunk-writes`, `region-file-compression`, `use-native-transport`, `status-heartbeat-interval`:
  about vanilla's own files, sockets and management port.

`hardcore` is [010i](VMC-010i.md); the resource pack, code of conduct and report link are [054a](VMC-054a.md).

Client runs of M7 (2026-12-26), all passed: near the world's spawn a block broken or placed comes
back under a red line, and 25 blocks away it does not.
