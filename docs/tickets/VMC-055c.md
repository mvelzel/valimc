# VMC-055c — Players and world data to and from vanilla worlds

Status: Planned
Milestone: M5
Depends on: [VMC-055b](VMC-055b.md).

An imported world has its blocks and mobs, but its players start again with nothing,
the time is morning and the game rules are the defaults. An export copies the files
the import kept, so it sets time, weather and rules back to those of the day of the
import, and a player's things of ValiMC stay behind.

What 26.3 saves outside the region files, and what crosses today:

| Data | File | Import | Export |
|---|---|---|---|
| Spawn | `level.dat` | yes | yes |
| Generation settings | `data/minecraft/world_gen_settings.dat` | yes | yes |
| Scoreboard and teams | `data/minecraft/scoreboard.dat` | yes | yes |
| Command storage | `data/<namespace>/command_storage.dat` | yes | yes |
| Boss bars | `data/minecraft/custom_boss_events.dat` | yes | yes |
| Scheduled functions | `data/minecraft/scheduled_events.dat` | yes | yes |
| Data packs | `level.dat`, `datapacks/` | yes | yes |
| Maps | `data/minecraft/maps/` | yes | yes |
| Raids | the dimension's `raids.dat` | yes | yes |
| Statistics, advancements | `players/stats`, `players/advancements` | yes | yes |
| Player files | `players/data` | no | no |
| Game rules | `data/minecraft/game_rules.dat` | no | the kept file |
| Weather | `data/minecraft/weather.dat` | no | the kept file |
| World clocks, game time | `data/minecraft/world_clocks.dat`, `level.dat` | no | the kept file |
| Difficulty, default game mode | `level.dat` | no | the kept file |
| World border | the dimension's `world_border.dat` | no | the kept file |
| Random sequences | `data/minecraft/random_sequences.dat` | no | the kept file |
| Stopwatches | `data/minecraft/stopwatches.dat` | no | the kept file |
| Forced chunks | the dimension's `chunk_tickets.dat` | no | the kept file |
| Dragon fight | the End's `ender_dragon_fight.dat` | no | no |
| Wandering trader's timer | `data/minecraft/wandering_trader.dat` | no | the kept file |

The rows with a "no" or "the kept file" are this ticket's.

Acceptance:

- A vanilla player file with every field set comes back from ValiMC the same, but
  for the names listed here with their reason; checked by an oracle that has vanilla
  save and load it.
- Each world file likewise.
- A player file that does not read is left aside and named in the report; the
  player joins as new.
- An import keeps one player file in memory at a time.
