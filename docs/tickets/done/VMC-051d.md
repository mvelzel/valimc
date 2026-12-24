# VMC-051d — Maps

Status: Done
Milestone: M5
Depends on: VMC-051c (item frames), VMC-053q1 (command storages: world data beside
the region files), VMC-044b (villager trades), VMC-029e (loot tables).

Before: an empty map does nothing, a filled map shows nothing, the cartography table
opens nothing, and explorer maps come out of chests and trades without a map behind
them.

After: maps work as in vanilla, in the hand, on the wall and at the cartography table.

Slices:

| Slice | Holds |
|---|---|
| [051d1](VMC-051d1.md) | Map data and its owner, fresh maps, exploring, player markers, map packets, copying by crafting, saving, import and export |
| [051d2](VMC-051d2.md) | The cartography table: scaling, copying, locking |
| [051d3](VMC-051d3.md) | Banner markers and framed maps |
| [051d4](VMC-051d4.md) | Explorer maps in loot, trades and `/loot` |

Design shared by the slices:

- A map belongs to no section: players in different groups carry copies of it and
  frames in others show it. `Valimc.World.Maps` gives it one owner, a shard: a fixed
  number of processes, map id modulo their number. No process per map, no global one.
- Readers that need only what a map is (scale, locked, dimension, centre) read a row
  published in ETS and never call the owner.
- A session publishes what its player carries as one ETS row per map and tick, and
  tells the shard only when it starts carrying one. The shard ticks while it has
  carriers and reads the rows itself, so its mailbox does not grow with players.
- Sampling the terrain is native work on a dirty scheduler over published chunk
  snapshots. It never enters a group.
- A map id is taken from an atomic counter, with blocks of ids reserved on disk, so a
  crash never gives out an id twice.

Out of scope: map art tools of other servers, and drawing on a map by command.

In the client (M5 runs 3 and 4, 24 December), seen: see its parts.
