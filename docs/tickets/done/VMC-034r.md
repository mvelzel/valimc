# VMC-034r — Cushions

Status: Done
Milestone: M6
Depends on: VMC-046a (riding), VMC-051c1 (what hangs)

## What and why

The sixteen cushions of 26.3 are items that do nothing yet. A player must be
able to lay one on a floor, sit on it, get up again and break it, and others
must see that, as in vanilla (`CushionItem`, `Cushion`).

## Acceptance

- Oracle stage `cushions`: vanilla's own `Cushion` and `CushionItem` in a probe
  level and our rules agree on where a click lays one (every block state's top,
  the hopper, cauldron and composter clicked inside, slabs, carpets, snow,
  covered and suffocated places), whether one stays where it is, what fire and
  lava do, its hits, its data in NBT and on the wire, and its item.
- A connection test: one player lays a cushion, sits and gets up; another sees
  the cushion, who sits on it, and that it is taken while it is; it breaks.
- A cushion comes back after a crash with its colour and name, and goes with its
  player out of the game and back. Vanilla's saves read and write the same.

## Design

- A cushion is an object of its section that nothing ticks
  (`Body.still?/1`), like what hangs: `Entity.Attached` is what the two kinds
  share (`BlockAttachedEntity`), `Entity.Hanging` and `Entity.Cushion` their
  rules. Its floor is looked at on the same turn of 101 ticks, and its blocks
  read again only when a chunk around it changed.
- It is a vehicle of one place that never moves (`Section.Riding`). The section
  gives its mobs only the cushions somebody sits on, and every one once after
  they changed, as a mob saved on one names it.

## Decisions

- A cushion's colour is kept by its name, as saves have it; the wire has the
  dye's number.
- Its floor, and fire and lava at it, are read once in 101 ticks, and at once
  for fire as it is laid. Vanilla's cushion burns the same way: nothing else of
  it ticks.
- An item lightning struck out of a cushion is spared from fire for the ticks
  vanilla gives it (`Entity.ItemMotionState.spared`).
- The one who leaves the game on a cushion takes it along, as a boat with one
  player in it.
- Dyeing one is a recipe, not a click.

## Differences from vanilla

- An invulnerable cushion in fire or lava stays, but is not shown burning.
- Laying one asks what holds it of the player's own section and its
  neighbours in the group; a cushion just over a group's border does not count
  as in the way.
- A cushion far below the world is not discarded: nothing moves it there.

## Client scenarios

1. Lay cushions of several colours on a floor, a slab, a carpet and in a
   cauldron: each lies on what was clicked, turned to the player.
2. Sit on one (right click), look around, get up by sneaking: sounds as one sits
   down and gets up, and the player stands on it. A second player sees this and
   cannot sit there meanwhile.
3. Break one with a click; break the floor of another: it falls as an item
   within five seconds.
4. Leave the game sitting on one and come back: still sitting.

## Reference

`CushionItem`, `Cushion`, `BlockAttachedEntity`, `Entity.removePassenger`,
`getDismountLocationForPassenger`, `LightningBolt`.

## Checks

Stages `cushions` (36,008 clicks, 6,000 floors, 19 saves, 192 hits, 32 items, 60
seats), `hangings`, `entity_facts`, `vehicles`, `boats`; `test/cushion_test.exs`,
`test/cushion_connection_test.exs`, `test/m5_persistence_test.exs`; the full suite.

In the client (M6 run 1, 24 December): laid on grass, slab, carpet and a cauldron, sat on, left, broken, and still sat on after a rejoin. PASS; which way each faced was not clear in the pictures. What a second player sees is in [VMC-097f](../VMC-097f.md).
