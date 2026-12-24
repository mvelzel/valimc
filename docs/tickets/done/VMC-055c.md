# VMC-055c — Players and world data to and from vanilla worlds

Status: Done
Milestone: M5
Depends on: [VMC-055b](VMC-055b.md).

An imported world had its blocks and mobs, but its players started again with
nothing, the time was morning and the game rules were the defaults. An export copied
the files the import kept, so it set time, weather and rules back to those of the day
of the import, and a player's things of ValiMC stayed behind.

What 26.3 saves outside the region files, and what crosses:

| Data | File | Import | Export |
|---|---|---|---|
| Player files | `players/data` | yes | yes |
| Statistics, advancements | `players/stats`, `players/advancements` | yes | yes |
| Spawn, game time, default game mode, difficulty | `level.dat` | yes | yes |
| Hardcore, the world's name, whether commands are allowed | `level.dat` | no | the kept file |
| Generation settings | `data/minecraft/world_gen_settings.dat` | yes | yes |
| Data packs | `level.dat`, `datapacks/` | yes | yes |
| Game rules | `data/minecraft/game_rules.dat` | yes | yes |
| Weather | `data/minecraft/weather.dat` | yes | yes |
| World clocks | `data/minecraft/world_clocks.dat` | yes | yes |
| Random sequences | `data/minecraft/random_sequences.dat` | yes | yes |
| Stopwatches | `data/minecraft/stopwatches.dat` | yes | yes |
| Scoreboard and teams | `data/minecraft/scoreboard.dat` | yes | yes |
| Command storage | `data/<namespace>/command_storage.dat` | yes | yes |
| Boss bars | `data/minecraft/custom_boss_events.dat` | yes | yes |
| Scheduled functions | `data/minecraft/scheduled_events.dat` | yes | yes |
| Maps | `data/minecraft/maps/` | yes | yes |
| World border | each dimension's `world_border.dat` | yes | yes |
| Forced chunks | each dimension's `chunk_tickets.dat` | yes | yes |
| Raids | each dimension's `raids.dat` | yes | yes |
| Dragon fight | the End's `ender_dragon_fight.dat` | yes | yes |
| Wandering trader's timer | `data/minecraft/wandering_trader.dat` | no | the kept file |

The trader's timer stays in the kept file as each of ValiMC's groups counts its own.
Of `chunk_tickets.dat` only `/forceload`'s tickets cross; a portal's run out within
seconds. An export numbers the raids anew.

## Decisions

- One table, `PlayerTag`, reads a player from vanilla's names and writes it, for the
  files and for `/data get`. The vehicle and the parrots are entities and use 055b's.
- What ValiMC does not hold comes back from the kept file with the export: the recipe
  book's open pages and filters, pearls in flight, post effects, the speeds in
  `abilities`, names of packs, and an item ValiMC cannot read while its slot is free.
- Left out, as they are over by the time a player is back: who hurt it and when, its
  last blast, the ticks it slept, `OnGround` and `spawn_extra_particles_on_fall`.
  `Invulnerable` is not a player's to have, and `Score` is written as the total of
  experience, which it is in vanilla until experience is taken away.
- Effects are in a vanilla file twice: themselves, and as modifiers of the player's
  attributes. ValiMC works the modifiers out, so an import leaves them out and an
  export writes them.
- The game time is vanilla's, no longer 0, so a time in a mob, a stopwatch or a
  scheduled function means the same on both sides.
- A vehicle ValiMC does not run stays in the world, kept, and its player stands where
  it sat. A player on a rider of its vehicle sits on the vehicle itself.
- A file that does not read is named in the report, logged and kept, and ValiMC starts
  without it; for a player file its `.dat_old` is tried first, as vanilla does. Raids,
  the scoreboard and the other files that used to stop the import are held to this too.
- An export reads players as it does regions, from their files and the log, so one
  whose first file was never written is in it.

## Results

The `world_crossing` stage has vanilla save a world in which no field of these files
is as in a new world and five players, one with a value for every name its loading
reads. ValiMC imports and exports it, and vanilla loads the original and the export
alike. An export without the kept files is compared too: only the names above are
missing from it.

Client: in a vanilla world a player with worn and enchanted gear, a filled ender
chest, levels, effects and a bed leaves the game on a horse in the evening, with
`keep_inventory` on and a border set. After the import they join on the horse with
all of it, at that time and with that border; after an export they are again so in
vanilla.

Reference: 26.3's `ServerPlayer`, `Player`, `PlayerDataStorage`, `PrepareSpawnTask`,
`PrimaryLevelData` and every `SavedDataType`.

Client run 6, December 24, 2026: a world played on the client was exported, opened by Mojang's dedicated server without a warning (589 chunks; its frames, maps, stands, displays and 58 animals counted there), saved by it and imported again. The player joined where they had stood with their items, level, map, sidebar and advancements; cake, ore, signs, frames, stands and banners stood as before.
