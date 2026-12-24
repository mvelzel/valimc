# VMC-045d — Conduits and potent sulfur

Status: Done
Milestone: M5
Depends on: [VMC-045b1](VMC-045b1.md) (how a beacon ticks and gives effects).

Both blocks are saved and come and go with a vanilla world, but a player could place
neither. Potent sulfur also has the state its neighbours give it: dry, wet, dormant, erupting
or continuous. Neither did anything: vanilla does the rest in their block entities' ticks.

## What was missing

| Block | Vanilla | Here |
|---|---|---|
| Conduit | works in 3×3×3 of water with 16 frame blocks around it | nothing |
| | Conduit Power for players in water or rain, further for a larger frame | nothing |
| | with all 42 frame blocks, hurts one hostile mob near it at a time | nothing |
| | sounds as it starts, works, stops and strikes; shows its target | nothing |
| Potent sulfur | wet or dormant: nausea for who breathes at the surface above it | nothing |
| | dormant and erupting take turns, for a time its place and depth set | stays dormant |
| | erupting or continuous: throws up what is in its column | clients alone did |
| | a sound, a block event and a game event as it erupts | nothing |

## Design

- A section keeps an index of its conduits and of the potent sulfur that is not dry
  (`Valimc.World.Section.Springs`), made again only when its block entities change and
  kept up by block changes. A section without any compares one term a tick.
- The rules are pure (`Valimc.Blocks.Conduit`, `Valimc.Blocks.PotentSulfur`) and replayed
  against the block entities themselves.
- They tick with the other block entities, after the entities. Frames, mobs and columns
  are read from the whole group, so they work across a section's border.
- A player's client throws its own player up. The server only keeps the fall short, as
  vanilla's does.

## Acceptance

- Whether a conduit works, its frame, its reach, whom it gives what, its choice of a
  target and when it strikes equal `ConduitBlockEntity`'s over random frames.
- The surface above potent sulfur, whom the gas reaches, the height of the column, what
  is thrown and the lengths of its turns equal `PotentSulfurBlockEntity`'s over random
  columns.
- A conduit's target and a geyser's countdown are saved and exported as vanilla's.
- A mob over the section's border is struck and thrown like any other.

Reference: 26.3 `ConduitBlockEntity`, `ConduitBlock`, `PotentSulfurBlockEntity`,
`PotentSulfurBlock`.

## Decisions

- Both are placed as blocks whose block entity holds nothing yet; the entry appears with
  the block.
- A geyser's countdown is written as a turn starts and as its section is saved, not every
  second. A conduit's target is written when it changes.
- The entities near all of a section's geysers are read once a tick, and the living near
  its gas once every ten ticks.
- Whether a player is in water or rain is asked of the player, who knows.

## Differences

- The Ender Dragon is never a conduit's target. In vanilla it is one while it is in water
  or rain.
- A falling block that a geyser holds up does not have its fall shortened, so an anvil
  there can hurt more than vanilla's.
- A target in a section that is not of the conduit's group counts as gone, as one that is
  not loaded does in vanilla.

## Checks

The `springs` stage replays 240 conduits with players around them, 3,000 columns over
potent sulfur (surface, countdown, turn, column, throw and cloud), what the gas passes
for all block states, and 16,000 eyes in random scenes. `springs_region_test` has both at
a section's border and a countdown over a restart, `springs_connection_test` what a player
gets, and `native_mob_section_test` the throw of a native mob.

## Left

- Client: build a conduit's frame under water with 16 and with 42 blocks, and hear it
  start, hum and stop; dive with its power; watch it strike a drowned; stand at the
  surface over still potent sulfur; ride a geyser over lava, and wait for one over magma
  to erupt and rest.

In the client (M5 runs 2 and 3, 24 December), seen: a conduit opening in its frame, its power and
clear view, a drowned hurt by it; potent sulfur's gas, nausea and eruption.
