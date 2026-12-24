# VMC-031d — What still ignored its random tick or its neighbours

Status: Done
Milestone: M5
Depends on: [VMC-031c](VMC-031c.md) (fire), [VMC-039d](../VMC-039d.md) (the
weather's work in the random phase), [VMC-047a](VMC-047a.md) (redstone
components), [VMC-081g1](VMC-081g1.md) (random ticks).

Vanilla's list of randomly ticking blocks, and of `tick`, `updateShape` and
`neighborChanged` overrides, was compared with what is live. A good part of the
world still stood still: a felled tree's leaves hung in the air, copper stayed
new, vines and mushrooms did not spread, a cave's dripstone never grew. This
slice puts in, in the block rules so that it works across the sections of a
group:

- **Leaves** keep their distance to a log as neighbours change and decay at a
  random tick, with their drops.
- **Copper** weathers in every shape that is not a chest (chests did already),
  slowed by younger copper nearby. **Copper bulbs** switch on each rising edge
  and give a comparator 15 when lit.
- **Mushrooms** and **vines** spread, **chorus** flowers grow and chorus plants
  break when their support goes, **eyeblossoms** open at dusk and close at dawn
  and pass it on around them, also in pots.
- **Dripstone** and sulfur spikes grow, fall when their hold goes (hurting what
  they hit) and break; dripstone fills cauldrons and dries mud to clay.
- **Dried ghasts** take up water, **nether portals** let zombified piglins
  through, **scaffolding** follows its support and falls,
  **sponges** absorb water, **big dripleaves** tilt under what stands on them,
  **heads** hear redstone, and **suspicious sand and gravel** fall.

Decisions:

- Everything that only reads and writes cells runs in Rust in the random phase
  and the block rules' own runs, with the level random's draws in vanilla's
  order. What spawns a mob (dried ghasts, portals) is an Elixir block behaviour
  like the turtle egg's.
- A leaf's distance is a table lookup per state, because a felled forest asks it
  hundreds of thousands of times.
- Sounds the rules play are named in `priv/physics/redstone.json`, whose list
  the rules and the section already share by index.

Left out, with the reason:

| Block | Why |
| --- | --- |
| Composter, brushing suspicious blocks | work blocks and their items, VMC-034 |
| Sculk sensors, shriekers, catalysts | VMC-051e |
| Creaking heart, copper golem statue poses | their mobs, VMC-043m |
| The ghastling that leaves a dried ghast | its mob, VMC-046d |
| Detector rails | their minecarts, [VMC-046b2](VMC-046b2.md) |
| Conduit, potent sulfur | block entity tickers of their own, [VMC-045d](VMC-045d.md) |
| Command, structure, jigsaw and test blocks | VMC-053r |

Acceptance:

- Scenes over hundreds of ticks equal vanilla's cell for cell with their events
  and sounds, across section lines (`wild` stage).
- A felled forest decays without costing a tick
  (`bench/felled_forest.exs`, measured).
- Nothing a block entity holds is lost when copper weathers.
- On the client: a felled tree's leaves vanish, a bulb toggles, a stalactite
  falls on the player.

Reference: 26.3 `LeavesBlock`, `ChangeOverTimeBlock`, `WeatheringCopper` and its
shapes, `CopperBulbBlock`, `MushroomBlock`, `VineBlock`, `ChorusFlowerBlock`,
`ChorusPlantBlock`, `EyeblossomBlock`, `FlowerPotBlock`, `SpeleothemBlock`,
`PointedDripstoneBlock`, `SulfurSpikeBlock`, `AbstractCauldronBlock`,
`DriedGhastBlock`, `NetherPortalBlock`, `ScaffoldingBlock`, `SpongeBlock`,
`BigDripleafBlock`, `AbstractSkullBlock`, `BrushableBlock`, `BlockScanUtils`,
`BlockPos.manhattanOrdered`.

Results: the rules are `rules::wild` and `rules::dripstone`; the mobs' part is
`Blocks.DriedGhast` and `Blocks.NetherPortal`. The `wild` stage replays
WildOracle's scenes cell for cell with their events and sounds. ExUnit covers
falls that hurt, dripleaves under a mob, a statue's name as it ages, and what
dried ghasts and portals do. The 107 vanilla stages this touches, the whole suite
and the crates' tests pass.

A felled forest: 625 oaks with 40,625 leaves on one section, all rotting at once
(`bench/felled_forest.exs`, a host under a load of 65 to 75 on ten cores, which
stretches the wall time; the processor time is what the whole VM took).

| Felled | Drops | Median tick | 99th percentile | Slowest | Processor time |
| --- | --- | --- | --- | --- | --- |
| nothing | either | 0.06 ms | 0.3 to 0.6 ms | 0.7 ms | 0.1 ms a tick |
| 1 tree a tick, 140 ticks | off | 3.6 ms | 17 ms | 30 ms | 3.4 ms a tick |
| 1 tree a tick, 140 ticks | on | 6.0 ms | 78 ms | 215 ms | 4.2 ms a tick, at most 33 ms |
| all 625 in one tick | off | 1.3 ms after the first 7 | | 1.3 s | 3.0 s in all, 603 ms the slowest |
| all 625 in one tick | on | 2.5 ms after the first 7 | | 950 ms | 2.8 s in all, 637 ms the slowest |

So a tree costs some 4 ms once, spread over the seven ticks in which its leaves
learn their distance. Felling a tree every tick stays within the tick. Only a
command that takes a whole forest's trunks in one tick makes the next seven slow.

Known deviations:

- A rule that reads past the edge of its group does nothing until the group reaches
  further; vanilla would load the chunk.
- A stalactite's own pending tick is not known to its shape update, so it may be
  asked to fall twice; the second finds nothing.
- A dripleaf tilts under feet higher than 0.6875 in its cell, in place of
  `onGround`; targets and dripleaves are hit by a projectile only when both are in
  one section.
- A dried ghast's changes update its neighbours, which vanilla leaves out.
- A crop does not break when a neighbour's change leaves it in the dark.

Client scenarios, to run with M5's handoff:

1. Fell an oak: its leaves vanish within a few minutes and drop saplings, sticks
   and apples. Leaves placed by hand stay.
2. A copper bulb with a button: each press toggles it, and a comparator behind it
   gives 15 while it is lit. With `/gamerule random_tick_speed 300` a copper block,
   a door and a lantern turn green; waxed ones do not.
3. Break the block a stalactite hangs from, standing under it: it falls and hurts.
   Under a stalactite with water above, a cauldron fills.
4. Open eyeblossoms at dusk, closed at dawn, one passing it on to the next.
5. Stand on a big dripleaf: it tilts and drops you, and comes back up. Pull the
   lowest scaffolding from a tower: it all falls. A sponge dries a pool.
6. A chorus flower grows; breaking the lowest plant brings the whole chorus down.

In the client (M5 runs 2 and 3, 24 December), seen: leaves going piece by piece after their trunk,
a copper bulb's two states, big dripleaf, a falling dripstone, scaffolding coming down as a whole.
