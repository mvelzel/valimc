# VMC-034u — Trial spawners and ominous trials

Status: Done
Milestone: M6
Depends on: VMC-042c (mob spawners), VMC-080 (trial chambers), VMC-044d (Bad Omen).

Generated trial chambers already place their trial spawners with their
configuration, but the blocks are inert. After this ticket they run the whole
trial: they find players, spawn waves scaled to them, eject rewards and rest; a
player with Bad Omen turns the trial ominous.

## Scope

- The configurations of the registry (`trial_spawner`) and the defaults of a
  trial spawner without one, generated.
- The state machine with everything it saves, its block states and their light.
- Finding players (range, line of sight, creative and spectators left out).
- Spawning: count per player, spawn data, place, collision, sight, rules, light
  limits, equipment from `equipment/trial_chamber*`.
- Ominous trials: Bad Omen becomes Trial Omen, the ominous configuration, the
  mobs swapped, `ominous_item_spawner` with what it drops or shoots.
- Rewards: the table picked, one ejection per player, cooldown.
- What clients see and hear: block entity data, level events, sounds.
- A spawn egg on a trial spawner; the game rules `spawner_blocks_work` and
  `spawn_mobs`, and peaceful.
- Kept over a restart, a crash and a handed over section; imported and exported.

Not here: vaults (034v).

## Decisions

- The machine is a pure module: a compound in, the compound and a list of
  effects out, drawing from a random the caller passes. The group that owns the
  section drives it, as it drives creaking hearts, since its players and mobs
  may stand in any section of the group.
- The spawner's block entity compound stays the one durable state, so saving,
  handing over, import and export need nothing of their own.
- A spawn attempt runs in the native spawn kernel, where the ordinary mob
  spawner's runs, on the same resident world.
- A section without a trial spawner compares one reference per tick.
- A mob that crosses a border, or whose section holds it back while it plans,
  is out of every section for a moment. It counts from where it was last seen
  for a few ticks, so a trial does not lose it.
- An item spawner shoots by the dispenser's configuration of the item, but
  always by its power: a fire or wind charge, which a dispenser lets go by a
  direction of its own, falls straight down.

## Acceptance

- A stage compares our machine with vanilla's `TrialSpawner` tick by tick with
  the same random numbers: state, saved data, spawned mobs, level events, sounds
  and rewards, for ordinary and ominous trials, with players coming, leaving and
  dying mobs; and the item spawner's place, time and what comes out.
- The equipment tables give vanilla's stacks.
- A connection test: a player starts a trial, a watcher sees the spawner change,
  the mobs, the events and the reward.
- State survives a restart, a crash and a section handed over; what vanilla saves
  is imported and exported unchanged.

Reference: 26.3 `TrialSpawnerBlock`, `TrialSpawnerBlockEntity`, `TrialSpawner`,
`TrialSpawnerState`, `TrialSpawnerStateData`, `TrialSpawnerConfig(s)`,
`PlayerDetector`, `OminousItemSpawner`, `EquipmentUser`.

## Results

- The stage `trial_spawners` runs 13 trials of 14,160 ticks against vanilla's
  classes from the same random: every action in order, the random after each
  tick, the saved compound and what clients are sent. It also hangs an item
  spawner with each of 17 items until it lets it fall. `loot` covers the
  equipment and the ominous tables.
- `Valimc.TrialsRegionTest`: a trial over a section's border goes on after a
  crash and a hand-over and pays; what hangs over it is not felt by a plate,
  pushed by a piston or hurt by an explosion.
- `Valimc.TrialsConnectionTest`: what a player and a watcher are told of a trial
  that starts, turns ominous and gets a spawn egg.
- `/ride` onto an item spawner or a marker fails as in vanilla.

## Differences from vanilla

- A trial's random is its group's, not the level's, as all of a group's spawning.
- An item spawner keeps its age over a restart; vanilla starts its wait over.
- What it shoots names it as owner in the packet that spawns it; vanilla sets
  the owner just after.
- Spectral arrows fall as items until VMC-034z gives them a body.

## Client scenarios

1. In a trial chamber, walk up to a trial spawner in survival: it lights up,
   flames and mobs come; kill them all: it opens, throws out a reward and rests,
   dim and smoking.
2. Drink an ominous bottle and go near one: the omen's icon changes to Trial
   Omen, the spawner burns blue, its mobs wear armor, and items hang over
   the player and fall: potions, arrows, charges.
3. Use a spawn egg on a trial spawner in creative: the mob within turns.

## Seen in the client

In a found trial chamber: a spawner lights up, sends its mobs, opens, throws out its reward and
rests dim and smoking; after an ominous bottle it burns blue and the subtitles tell of ominous
items; a spawn egg turns a zombie inside it. A vault lights up near a player, opens for its own
key once and refuses the other.
