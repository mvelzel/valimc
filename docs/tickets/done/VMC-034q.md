# VMC-034q — Fishing

Status: Done
Milestone: M6
Depends on: VMC-037o (projectiles), VMC-046 (riding, a hook flies past its owner's boat)

## What and why

A fishing rod does nothing yet. A player must be able to cast it, wait for a
bite, reel in fish, treasure and junk, and pull mobs, items and vehicles with
it, as in vanilla. Other players see the hook, its line and its bites.

## Acceptance

- Oracle stage `fishing`: vanilla's own `FishingHook` in a probe level and our
  kernel give the same hook tick by tick, bit for bit, from the same random
  state: the cast, flight, walls, world border, floor, entities and items hit,
  currents, bubble columns, bobbing, open water, waiting with rain and under a
  roof, the lure, the bite and its end, particles and sounds, and what ends a
  hook. The wear a reel costs and the motion of what it pulls and catches too.
- A connection test: an angler and a watcher see the hook come, bite and go,
  and the rod wear; no record of its section knows the hook.
- A hook that crosses into another section goes on as it was.

## Design

- **Kernel** (`valimc_core::physics::hook`): one call per tick runs the
  section's hooks whole, with the hook's own random (`java.util.Random`'s
  state, kept with the hook) and the one vanilla seeds from the hook's UUID
  and the game time. Only a hook in the water needs the weather and the sky
  above it, which its section reads for it.
- **Entity**: `minecraft:fishing_bobber` is an object of its section, moved in
  the section's projectile tick. A section without hooks does nothing for them.
- **Never saved**: a hook is no part of what a section writes (its journal,
  frames, checkpoints and exports pass over it). A section handed to another
  owner takes its live hooks along.
- **The line**: the session holds which hook is out (`player.fishing`, never
  saved) and the group's row of the player names it while a rod is in a hand.
  A hook whose angler is gone, dead, a spectator, without a rod, further than
  32 blocks away or fishing with another hook ends in its next tick. So death,
  leaving, and changing dimension need no code of their own. The session is not
  told: it learns at the next use, which finds no hook and casts.
- **Reel**: the session asks the group once; the hook's section pulls or rolls
  the loot, drops the catch, gives the orb and removes the hook, and answers
  with the wear and what the statistics and `fishing_rod_hooked` need.
- **Loot**: `gameplay/fishing` rolls with the hook as its entity, whose
  `fishing_hook/in_open_water` gates the treasure, the hook's biome (bamboo from
  a jungle) and the rod's luck with the angler's. The `loot` stage compares 2000
  catches.

## Decisions

- Projectiles take bubble columns' lift without a boat's or mob's bound
  (`Projectile.onInsideBubbleColumn`), so `passage` knows three kinds of body.
- The ray of a body that has fallen more than 2.5 blocks meets powder snow. Only
  a hook has a fall distance among what the shared ray serves.
- The bubbles over a column are now one function for players and hooks
  (`Protocol.Particles.bubbles/2`).

## Differences from vanilla

- A catch is drawn from a seed of its own, as every other drop, not from the
  world's sequence of the table.
- The honey block's entity event 54 is not sent for a hook: its client ignores it.
- `fishing_rod_hooked` tests its `item`; a data pack's `rod` and `entity`
  conditions are not read.
- A reel in the few milliseconds the hook's section waits for a storage write
  does nothing; the next click does.

## Client scenarios

1. Cast at a pond: throw sound, the bobber flies on its line, splashes and bobs.
   Wait for the wake of bubbles, the dip and splash, then reel in: a fish flies
   to the player and experience comes.
2. Cast at a cow and reel: it is pulled over. Cast at a dropped item: it flies in.
3. Switch to another item with the line out: the bobber and line go.
4. A second player sees the bobber, line and bite, and is pulled when hooked.

## Reference

26.3: `FishingHook`, `FishingRodItem`, `Projectile`, `ProjectileUtil`,
`Entity.move`, `ClipContext.Block.FALLDAMAGE_RESETTING`, `HoneyBlock.fallOn`,
`FishingHookPredicate`, `FishingRodHookedTrigger`, `BuiltInLootTables.FISHING`.

## Checks

Stages `fishing` (258 casts, 42059 ticks, 148 bites and 254 reels), `loot`,
`projectiles`, `boats`, `minecarts` and `entity_facts`;
`test/fishing_connection_test.exs`; the full suite.

## Seen in the client

Line, bobber, wake, dip, splash, a catch that flies over with its experience, a cow and a dropped
diamond pulled in, a second player pulled in with both seeing the line, and the line gone when
another slot is chosen.
