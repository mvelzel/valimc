# VMC-055d — A world to the next version of Minecraft

Status: Done
Milestone: M7
Depends on: [VMC-055c](VMC-055c.md). Slice 055d of [VMC-098](../VMC-098.md).

ValiMC's records name blocks, items and entities by the ids of one version, so a world of another
one is refused at the start ([055a](VMC-055a.md)). This settles how a world gets across, and
what a new version asks of the server.

## The way across

Export with the old ValiMC, import with the new one ([hosting](../../hosting.md#move-to-another-version-of-minecraft)).
The export is a vanilla world, so vanilla's own upgrade stands between them wherever ours does not
reach. No second upgrade of ValiMC's own records is needed, and none has to be kept working.

`scripts/rehearse_upgrade.py` walks it with real servers: an older vanilla server makes a world with
known blocks, items, mobs, scores and command storage, ValiMC takes it in, plays it, adds a block and
exports it, and the next version opens it with `--forceUpgrade`. The same twenty questions are asked
at each step.

| World from | Through | Into 26.4.1 |
|---|---|---|
| 26.2 | ValiMC directly | every answer the same |
| 26.2 | vanilla 26.3, then ValiMC | every answer the same |
| 1.21.11 | vanilla 26.3, then ValiMC | every answer the same, after the repair below |

**Found and repaired.** Vanilla's `--forceUpgrade` rewrites chunks, but only moves the files of players
and of saved data and leaves them at the version that wrote them. ValiMC refused anything older than
26.2, so a 1.21.11 world lost its scoreboard, teams, game rules, command storage and every player who
had not joined since. `Storage.DataFix` now starts at 1.21.11: four more fixes, with vanilla checking
chunks, entities and, new, whole players, and that nothing in sixteen kinds of saved data changes in
between (stage `world_upgrade`).

A world older than 1.21.11 keeps its chunks this way. Its player files and saved data are named in the
import's report and left aside, unless vanilla has written them anew: a player by joining once.

## What the next version asks of the server

26.4 came out on December 8, 2026; 26.4.1 is protocol 779, data version 5141. Mojang's reports for it
against 26.3's:

- 25 new blocks, 28 items, 2 entity types, 1 effect with 2 potions, 59 sounds; nothing taken away but
  two entries of the fluid registry, whose flowing forms are gone as fluids of their own.
- Another login: `hello` and `login_compression` became `key`, `setup_compression` and
  `apply_options`; commands are also sent before play, and their argument types were renamed.
- 535 of 8,800 data files are new or changed, 140 of them of the world's generation.

The steps are in [development](../../development.md#a-new-minecraft-version). Doing it is not part of M7,
which measures against 26.3.
