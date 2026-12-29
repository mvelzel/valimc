# Run and configure

## server.properties

A server that finds a `server.properties` where it runs (or at `VALIMC_PROPERTIES`) reads
it as vanilla does, at the start, and never writes it. Each setting is also a variable,
which goes before the file: `spawn-protection` is `VALIMC_SPAWN_PROTECTION`, `rcon.port` is
`VALIMC_RCON_PORT`. Without either a setting has vanilla's default, except:

| Setting | Variable, where it has another name | ValiMC's default |
|---|---|---|
| `server-ip` | `VALIMC_BIND` | `127.0.0.1`; empty in the file is every address |
| `server-port` | `VALIMC_PORT` | |
| `level-name` | `VALIMC_WORLD` | |
| `level-seed` | `VALIMC_SEED` | |
| `gamemode` | `VALIMC_GAME_MODE` | `creative` |
| `enable-rcon`, `enable-query` | `VALIMC_RCON`, `VALIMC_QUERY` | |
| `online-mode` | | `false` |
| `white-list` | | `false` |
| `max-players` | | `512` |

A new world beside such a file is vanilla's terrain, without one it is flat. `hardcore` counts only
when the world is made. The server
list shows the `server-icon.png` (64 × 64) beside the file. Which settings do nothing, and why, is in
[VMC-010h](tickets/done/VMC-010h.md).

`/whitelist on` and `/setidletimeout` save their choice in the world, which goes before both.
`gamemode` and `difficulty` work the other way round, as in vanilla: given, they are the world's at
every start, whatever `/defaultgamemode` and `/difficulty` said before; not given, the world keeps its own.
`spawn-protection` keeps everyone who is no operator from changing blocks around the world spawn
once the server has an operator, and not while every player is one (`VALIMC_OPERATORS=*`).

Before they play, clients can be asked two things. `enable-code-of-conduct` shows the text in the
folder `codeofconduct` beside the settings file: a `.txt` per language (`en_us.txt`), and `en_us` for
who has no text of their own. `resource-pack` offers a pack by its address, with `resource-pack-sha1` and
`resource-pack-prompt`; `require-resource-pack` turns away who rejects it. `bug-report-link` is a
link in the pause screen. With `allowed-connection-ids`, ids apart by commas, only who joins by an
address that names one gets in (`play.example.org?_id=friends`).

## Variables

`config/config.exs` sets runtime bounds and defaults. Beside the settings above:

| Variable | Meaning |
|---|---|
| `VALIMC_PROPERTIES` | The settings file; `server.properties` where the server runs by default |
| `VALIMC_BIND` | Listen address; default `127.0.0.1` |
| `VALIMC_PORT` | TCP port; default `25565` |
| `VALIMC_WORLD` | World storage directory; default `world`. One server at a time can open it |
| `VALIMC_BACKUPS` | Where [backups](hosting.md#back-up-and-restore) go; default `backups` beside the world |
| `VALIMC_BACKUP_HOURS` | Hours between automatic backups; default `0`, only on `/backup` |
| `VALIMC_BACKUP_KEEP` | How many backups stay; default `10` |
| `VALIMC_GENERATOR` | Terrain of a new world: `flat` (default) or `vanilla`; recorded in its `world.json` |
| `VALIMC_SEED` | Seed of a new vanilla world (64-bit integer); random by default |
| `VALIMC_LEVEL_TYPE` | World preset of a new vanilla world (`level-type`): `minecraft:normal` (default), `large_biomes`, `amplified`, `single_biome_surface` or `flat`; an unknown one is normal, debug worlds are refused |
| `VALIMC_GENERATOR_SETTINGS` | A flat world's layers and biome (`generator-settings`, vanilla's flat settings JSON); flat worlds with features or lakes are refused |
| `VALIMC_VIEW_DISTANCE` | Server view distance (`view-distance`, 2..32, default 10): each client gets the distance it requests, at least 2 and at most this |
| `VALIMC_SIMULATION_DISTANCE` | Distance around each player that receives simulation tickets (`simulation-distance`, 2..32, default 10), capped by the server view distance and independent of the client render distance |
| `VALIMC_PROFILER_BIND` | Diagnostic HTTP listen address; default `127.0.0.1` (Compose listens inside the container on `0.0.0.0`) |
| `VALIMC_PROFILER_HOST_IP` | Compose-only host address for publishing diagnostic TCP 8080; default `127.0.0.1` for SSH, `0.0.0.0` for public IPv4 |
| `VALIMC_PROFILER_PORT` | Diagnostic HTTP port; default `0` (an available port), `8080` in Compose |
| `VALIMC_PROFILER_URL` | HTTP(S) origin printed in `/spark` links and used by LiveView/WebSockets; Compose defaults to `http://localhost:8080` for an SSH tunnel |
| `VALIMC_RESPAWN_RADIUS` | The `respawn_radius` game rule's value for a world that never set it (`/gamerule` wins): new players and bedless respawns appear within this many blocks of the world spawn; default 10 |
| `VALIMC_RANDOM_TICK_SPEED` | The `random_tick_speed` game rule's value for a world that never set it (`/gamerule` wins), 0 to 4096; default 3 |
| `VALIMC_GAME_MODE` | New/legacy player mode: survival, creative, adventure, spectator |
| `VALIMC_ENCRYPTION` | Offline RSA/AES transport test; does not authenticate accounts |
| `VALIMC_OPERATORS` | Command operators: comma-separated names added to `ops.json` at startup, or `*` for every player; none by default, everyone under `mix run` in development |
| `VALIMC_CONSOLE` | Whether commands are read from standard input (`true` outside tests) |
| `VALIMC_MAX_LOGINS_PER_ADDRESS` | Connections one public address may have open before they play; default `32`, `0` for no limit (a proxy at a public address). Local and private addresses have none |

A new vanilla world records its generation settings in `world.json` as vanilla
writes `world_gen_settings.dat`, and exports write that file.

Data packs go in the world's `datapacks` folder, as folders or zips with a
`pack.mcmeta`. Their functions, predicates, loot tables, advancements, recipes
and tags of every registry load at the start and with `/reload`, while people play; `/datapack` chooses and orders the packs, and `datapacks.json` in the
world keeps the choice. A pack that changes worldgen needs its facts
extracted first: run `mix valimc.worldgen_packs WORLD` (needs the research
toolchain) with the server stopped, after every change of such a pack or of which of
them are chosen. A world whose chosen worldgen packs have no facts is refused with the
reason. A file that cannot be read is named in the log and passed over.

Enchantments, damage types, paintings, jukebox songs, instruments, trims, banner and pot patterns,
chat types, sulfur cube archetypes, clocks, timelines, dimension types, dialogs, block transformers,
block state providers, biomes and the variants and sounds of animals are read once, when the server
starts, and `/reload` leaves them. `biomes.json` in the world keeps the names its chunks are saved
with, and a biome that is gone becomes plains. One that is broken, or that a
tag names without its being there, stops the start with a list of all of them. What
else a pack holds is ignored. A dimension type may not reach below -64 or
above 320. The log names each effect
of an enchantment that ValiMC does not know.

Structures that structure blocks save are in the world's `generated` folder, as
vanilla has them (`generated/NAMESPACE/structure/PATH.nbt`); files put there can
be placed with `/place template`. A file is read when it is first used, and again
after `/reload`.

Operators get their `ops.json` level (4, `operator_level`, for `/op`) and the
commands of that level; other players get level 0. The world directory holds
vanilla's `ops.json`, `whitelist.json`, `banned-players.json`, `banned-ips.json`
and `usercache.json`. Saved modes take precedence. Non-creative gameplay remains incomplete. Online and
offline UUID saves are separate; mode changes do not migrate files.

```sh
VALIMC_PORT=25566 VALIMC_WORLD=/tmp/valimc-world mix run --no-halt
iex -S mix
# In IEx: Valimc.Data.Metrics.snapshot()
# Graceful shutdown: System.stop()
```

A release uses `bin/valimc start`, `rpc`, and `stop`. Stop gracefully so dirty
state can save; verify the process/release before shutdown. Do not replace the
release assigned to a tester. Storage failure can prevent the final save.
