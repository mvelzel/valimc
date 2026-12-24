# VMC-034v — Vaults and ominous vaults

Status: Done
Milestone: M6
Depends on: VMC-034u (trial spawners), VMC-080 (trial chambers), VMC-032c6 (item holders).

Trial chambers already place their vaults with their configuration, but a key
does nothing. After this ticket a vault lights up for whom it may still reward,
shows what it may hold, takes its key and throws out the loot, once a player.

## Scope

- The defaults of a vault's configuration, generated; its own, read from its
  compound with vanilla's lenience.
- The states with their light, finding players (creative ones too), the shown
  item and its turns, unlocking, ejecting one by one, remembering 128 players.
- The key: what fits, how many, what is refused with which sound, the
  statistic, the criterion and the swing.
- What clients see and hear: block entity data, level events, sounds.
- Kept over a restart, a crash and a handed over section; imported and exported.

Not here: what only the client draws (particles, the turning item, its hum).

## Decisions

- As with a trial spawner the machine is a pure module and the compound its one
  durable state; the group ticks it. What the two drivers share, block entities
  a group ticks, is a module of its own.
- The key is used in the call that uses the block, in the section's owner: the
  block, the compound and the player's hand change by one answer, as an item
  into a pot does. Who is connected then is looked up in the group's next tick,
  since a section does not know the players.
- When a vault looks for players again is written only when something else
  changed: one with nobody near writes nothing.

## Acceptance

- A stage compares the machine with vanilla's `VaultBlockEntity` tick by tick
  from the same random: states, saved and sent data, events, sounds, thrown
  items, and what each use of an item did, over both kinds, own configurations,
  creative players and spectators, and a vault with 128 rewarded.
- A connection test: a player with a key and a watcher see the vault wake, open,
  pay and close, and the second key refused.
- State survives a restart, a crash and a section handed over; what vanilla saves
  is imported and exported unchanged.

Reference: 26.3 `VaultBlock`, `VaultBlockEntity`, `VaultServerData`,
`VaultSharedData`, `VaultState`, `VaultConfig`, `PlayerDetector`.

## Results

- The stage `vaults` runs 10 vaults of 5,900 ticks against vanilla's classes from
  the same random, with every use of an item on them. It covers `total` and the
  sound of each ejection, the refusals' pace, ranges to the block, a key of four
  that carries a name, a configuration without a key, one that is invalid, one
  whose table does not exist, and 128 players remembered.
- `Valimc.TrialsRegionTest`: a vault that pays goes on after a crash and a
  hand-over, remembers whom it paid, and writes nothing with nobody near.
- `Valimc.TrialsConnectionTest`: a player and a watcher see it wake, take the key,
  pay and refuse the second; the statistic.
- A player's own client is told of an arm the server swings, as vanilla does,
  for every block used through a menu call.

## Differences from vanilla

- Vanilla forgets on a load how many items a payment began with, so the last ones
  sound higher after a restart; ours keeps it.
- Who is connected when a key goes in is looked up in the group's next tick.

## Client scenarios

1. Walk up to a vault in a trial chamber: it lights up, flames reach for the
   player and items turn inside. Walk off: it goes dark.
2. Use a trial key on it: it opens, throws its items out one by one, and goes
   dark. Use another: it refuses with a dull sound and keeps nothing.
3. The same with an ominous vault and an ominous trial key; its flames are blue,
   and a plain trial key does not fit.

In the client (M6 run 2, 24 December): a vault that lights, goes dark and lights again, opens for its key and throws its items one by one; blue flames on an ominous one. PASS. One set by a command without data takes the plain key, as in vanilla.
