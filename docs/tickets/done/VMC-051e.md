# VMC-051e — Game events and vibrations

Status: Done
Milestone: M5
Depends on: [VMC-031d](VMC-031d.md) (the blocks whose changes are heard),
[VMC-047a](VMC-047a.md) (redstone components), [VMC-025](VMC-025.md)
(sculk patches in generation).

Nothing in the world hears anything: sculk sensors and shriekers stand silent,
cannot be placed, and a catalyst does not bloom. This slice adds vanilla's game
events, emitted by what is live, and what listens to them:

- **Emitters.** Blocks that are placed, broken, changed, opened, switched and
  powered; fluids picked up and placed; containers opened and closed; steps,
  swimming, landings, splashes and flaps of players, mobs and items; shots and
  hits, hurts and deaths, explosions and lightning; eating and drinking,
  equipping, mounting, shearing, teleporting and primed fuses.
- **Sculk sensors** and **calibrated** ones pick the nearest vibration of a
  tick, let it travel, power their surroundings, tell a comparator its
  frequency and make amethyst resonate; wool stops a vibration.
- **Shriekers** answer a player with a shriek, darkness and the warden's
  warnings.
- **Catalysts** take the experience of what dies near them and spread sculk.

Decisions:

- **An event is no message.** A group runs its sections, its mobs and its
  players' sessions in one process, so an event is a call there
  (`World.GameEvents.emit/4`). It first asks which chunks lie within reach of a
  listener, a set the process keeps. Without a listener near, the event ends at
  that lookup and builds nothing.
- **What is heard waits for the listeners' tick.** Heard events are kept in
  order with their tick and handed out twice a tick: before the group's sections
  tick (what players did since the last one), and after them, before the
  listeners act, as vanilla's block entities act last. A listener picks by the
  tick and the order alone, so the result is vanilla's.
- **Only listeners at work tick**: those with a vibration on its way, a
  candidate, or a charge to spread. A silent sensor costs nothing.
- **Listeners belong to their section** and are found through an index the group
  keeps over its sections, so an event reaches across section borders. Between
  groups nothing is heard, and nothing can be: groups keep their loaded chunks
  at least 25 chunks apart, and a vibration reaches 16 blocks.
- **What moves is followed only near a listener.** At the end of a tick the
  group's bodies in the columns a listener reaches are compared with where they
  were a tick before (`World.Footsteps`); the mobs' and items' own code knows
  nothing of steps. What a mob does otherwise is read from what it shows: its
  health, its gear and the sounds it makes.
- **A block's event is read from its change** (`Blocks.Noises`), since the block
  rules only hand on the states before and after.
- The frequencies, tags, radii and blocks come from an oracle
  (`VibrationOracle`); sculk spreads with the generator's code, which now also
  runs in a live world.

Acceptance:

- Frequencies, tags and radii equal vanilla's; scenes of sensors, wool,
  amethyst, shriekers and catalysts equal vanilla's tick by tick
  (`vibrations` stage).
- An event without a listener near costs close to nothing, and a world full of
  sensors stays within its tick, both measured (`bench/vibrations.exs`).
- Sensors work across the sections of a group and survive a restart.
- On the client: a sensor lights up at a step and not at a sneaking one, a
  shrieker shrieks and darkens, a catalyst spreads sculk under a dying mob.

Reference: 26.3 `GameEvent`, `GameEventDispatcher`, `VibrationSystem`,
`VibrationSelector`, `SculkSensorBlock`, `CalibratedSculkSensorBlock`,
`SculkShriekerBlock`, `SculkCatalystBlock` and their block entities,
`SculkSpreader`, `SculkBlock`, `SculkVeinBlock`, `WardenSpawnTracker`,
`Warden.applyDarknessAround`, every caller of `gameEvent`.

## For the warden and the allay

- `World.GameEvents.listen(ref, position, radius)` from the mob's tick makes it a
  listener that moves, under any reference it chooses; `unlisten(ref)` ends it.
- `World.GameEvents.heard(ref)` gives what it heard up to the end of the last tick,
  each `%{event:, at:, source:, block:, tick:}`, the source with its uuid, kind,
  the player behind it, and whether it dampens.
- `World.Vibrations` is the listener itself, without a process or a block:
  `new(position, radius, :warden | :allay)`, `hears/2`, `occluded?/3`, `offer/3`,
  `advance/2`, `received/1` and the particle to an entity.
- `World.Listening.darken/3` gives the darkness of a warden near.

The warden (VMC-045c) and the allay (VMC-043l2) use them through `World.Section.Hearing`.

## Results

- The `vibrations` stage: 90 scenes of 240 ticks (22,058 events) of sensors,
  calibrated sensors, shriekers, wool, amethyst, comparators and repeaters across the
  corner of four sections, built and stepped in a live group with a player in it,
  equal vanilla's per tick: cells, sounds, particles with their travel time, raised
  events, darkness, avoided vibrations and warnings. 40 caves of 300 ticks (45,286
  writes) in which catalysts spread equal vanilla's on the block-update engine.
- ExUnit: a player's steps, landings, uses, meals and containers over a
  connection; a shrieker that warns and darkens it; a catalyst that takes its
  experience and a mob's; a vibration that outlives a restart; what moves and
  listens.
- The scenes found a fault in the live block rules: a change that crossed into a
  section whose tick was still to come scheduled its ticks one tick early there
  (water, redstone). It is gone.

- `bench/vibrations.exs`: one section with 200 cows and 64 observer clocks that each
  shut and open two trapdoors, 600 ticks, on a host busy with other work.

  | Listeners | Tick p50 | p99 | Max | CPU per tick | Events looked up per tick |
  | --- | --- | --- | --- | --- | --- |
  | None | 1.9 ms | 4.6 ms | 10.9 ms | 2.0 ms | 0 |
  | One sensor in a corner | 1.9 ms | 5.4 ms | 7.1 ms | 1.9 ms | 0.7 |
  | 1,024 sensors, 64 shriekers | 3.8 ms | 11.2 ms | 14.7 ms | 4.4 ms | 54 |

- With no listener the world costs what it did before game events: three alternating
  runs of each tree took 2.9 ms of CPU a tick after and 3.0 ms before, and the
  section's process did 76,600 reductions a tick against 74,700, where two runs of
  one tree differ by 10%. An event nobody hears takes 14 to 19 ns when nothing
  listens, and 47 to 116 ns when something does elsewhere.

Known deviations:

- Events raised inside a tick are judged (wool between, a sensor at rest) by the
  world at its end, not at the moment they happen.
- Listeners tick by section and place, not in the order their chunks loaded.
- Between groups nothing is heard.
- A mob's hurt is seen as its health drops at a tick's end, so one hit whose
  damage a heal undoes makes no sound; what an explosion's source did is nobody's.
- What moves is compared once a tick, so two steps in one tick are one.
- Not raised, though the thing itself is live: `/setblock … destroy`, a spawner's
  and an evoker's new mobs, a campfire's finished food, shears on tripwire and
  vines, and a mob mounting another.
- Not raised, since the thing is missing: fishing rods, goat horns, composters,
  brushed blocks, copper golems and creakings.

Client scenarios, to run with M5's handoff:

1. A sensor beside a lamp: it lights at a step and at a placed block, not at a
   sneaking step, nor with wool between. A particle flies to it.
2. A comparator behind a sensor gives another strength for a chest that opens than
   for a step. A calibrated sensor with a signal at its back hears only that.
3. Amethyst beside a sensor chimes and sets off a sensor further on.
4. In survival, not peaceful, a shrieker generated in the deep dark (or placed with
   `can_summon=true`): it shrieks at a step on it, answers with a warden's sound and
   darkens the screen.
5. Kill a cow beside a catalyst: no orbs, the catalyst blooms, and sculk with veins
   spreads over stone.

In the client (M5 runs 2 and 3, 24 December), seen: sensor and lamp at steps but not at sneaking
or behind wool, a shrieker's rings and the darkness, a catalyst's sculk and veins without orbs.
