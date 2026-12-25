# Run and configure

`config/config.exs` sets runtime bounds/defaults; `config/runtime.exs` reads:

| Variable | Meaning |
|---|---|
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
| `VALIMC_GENERATE_STRUCTURES` | `generate-structures` (`true` by default), recorded in the world's generation settings |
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
| `VALIMC_ONLINE_MODE` | Mojang account verification; login uses encryption |
| `VALIMC_OPERATORS` | Command operators: comma-separated names added to `ops.json` at startup, or `*` for every player; none by default, everyone under `mix run` in development |
| `VALIMC_WHITE_LIST` | Whether only operators and whitelisted players may join (`false` by default; `/whitelist on` and `off` save their choice in the world) |
| `VALIMC_ENFORCE_WHITELIST` | Whether whitelist changes disconnect players who are no longer listed (`false`) |
| `VALIMC_ACCEPTS_TRANSFERS` | Whether players sent here by `/transfer` on another server may join (`false`) |
| `VALIMC_PLAYER_IDLE_TIMEOUT` | Minutes without a player action before the player is disconnected; `0` (default) is off; `/setidletimeout` saves its own value in the world |
| `VALIMC_CONSOLE` | Whether commands are read from standard input (`true` outside tests) |
| `VALIMC_MAX_LOGINS_PER_ADDRESS` | Connections one public address may have open before they play; default `32`, `0` for no limit (a proxy at a public address). Local and private addresses have none |
| `VALIMC_RCON` | Whether RCON listens (`false`); it needs `VALIMC_RCON_PASSWORD` |
| `VALIMC_RCON_PORT` | RCON's port (25575) |
| `VALIMC_RCON_PASSWORD` | RCON's password; empty keeps RCON off |
| `VALIMC_BROADCAST_RCON_TO_OPS` | Whether operators see RCON commands' feedback as `[Rcon: …]` (`true`) |

A new vanilla world records its generation settings in `world.json` as vanilla
writes `world_gen_settings.dat`, and exports write that file.

Data packs go in the world's `datapacks` folder, as folders or zips with a
`pack.mcmeta`. Their functions, predicates, loot tables, advancements, recipes
and tags of every registry load at the start and with `/reload`, while people play; `/datapack` chooses and orders the packs, and `datapacks.json` in the
world keeps the choice. A pack that changes worldgen needs its facts
extracted first: run `mix valimc.worldgen_packs WORLD` (needs the research
toolchain) with the server stopped, after every change of such a pack. A world
whose worldgen packs have no facts, or add or remove biomes, is refused with the
reason. A file that cannot be read is named in the log and passed over. What else
a pack holds (item modifiers, enchantments and other registries) is ignored.

Operators get their `ops.json` level (4, `operator_level`, for `/op`) and the
commands of that level; other players get level 0. The world directory holds
vanilla's `ops.json`, `whitelist.json`, `banned-players.json`, `banned-ips.json`
and `usercache.json`. Saved modes take precedence. Non-creative gameplay remains incomplete. Online and
offline UUID saves are separate; mode changes do not migrate files. Signed chat and
proxy-IP policy remain unfinished.

```sh
VALIMC_PORT=25566 VALIMC_WORLD=/tmp/valimc-world mix run --no-halt
iex -S mix
# In IEx: Valimc.Data.Metrics.snapshot()
# Graceful shutdown: System.stop()
```

A release uses `bin/valimc start`, `rpc`, and `stop`. Stop gracefully so dirty
state can save; verify the process/release before shutdown. Do not replace the
release assigned to a tester. Storage failure can prevent the final save.
