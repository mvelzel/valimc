# VMC-010h — The settings of `server.properties`

Status: In progress
Milestone: M7
Depends on: VMC-010, VMC-009. Slice 010h of [VMC-098](VMC-098.md).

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

`force-gamemode`, `allow-flight`, `spawn-protection`, `pause-when-empty-seconds`,
`op-permission-level`, `function-permission-level`, `max-chained-neighbor-updates`, `max-world-size`,
`entity-broadcast-range-percentage`, `difficulty`, `initial-enabled-packs` and
`initial-disabled-packs`.

## Without effect, with the reason

- `management-server-*`, `text-filtering-*`, `enable-jmx-monitoring`: see [VMC-098](VMC-098.md).
- `max-tick-time`: vanilla ends itself when a tick takes a minute. Here a stuck owner is
  restarted by its supervisor and the rest plays on.
- `sync-chunk-writes`, `region-file-compression`, `use-native-transport`, `status-heartbeat-interval`:
  about vanilla's own files, sockets and management port.
- `hardcore` is 010i; the resource pack, code of conduct and report link are 054a.
