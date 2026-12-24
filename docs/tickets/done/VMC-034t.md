# VMC-034t — Brushes and what they uncover

Status: Done
Milestone: M6
Depends on: VMC-072a (loot), VMC-031d (falling suspicious blocks)

## What and why

Desert temples and wells, ocean ruins and trail ruins hide items in suspicious
sand and gravel, which a brush does nothing to yet. A player must be able to
brush one out, see the item come into view, and get it.

## Acceptance

- Oracle stage `brushing`: the brush's timing, sound and end, and
  `BrushableBlockEntity`'s count, cooldown, resets, dusted states, side and drop
  agree with vanilla's own classes, tick by tick over scripts of brushing and
  pausing. Which block becomes which, and their sounds, are generated.
- A connection test: a player brushes suspicious sand with a loot table; both it
  and another see the dusted states and the item, the other hears the brush; the
  item lies on the side brushed, the block is sand and the brush wore by one.
- The item uncovered so far stays after a crash; vanilla's saves are read and
  written. A section without brushing does nothing for it.

## Design

- `Blocks.Brushable` has the rules as a value: how often a block was brushed,
  until when it waits and when it starts to cover up again. The section keeps
  one for each block being brushed (`Section.Brushing`, in memory as vanilla's
  count is) and looks at those alone, two ticks after they were brushed.
- What a block hides is its preserved compound (`World.BlockEntities`): the first
  brush draws its table and writes the item there. The side it was brushed from
  goes only on the wire, as in vanilla.
- `Player.Brushing` is the use: every tick the player's ray must meet a block
  before any entity; the fifth of ten ticks brushes.

## Decisions

- The side brushed is kept in what clients hear of the block entity
  (`BlockEntities.show/3`), not in its compound: vanilla forgets it too.
- A block that takes the last brush while its section can take no edit keeps its
  find and waits for the next brush, so nothing drops twice.
- `Player.Look` finds what a look meets, blocks and entities; the spyglass uses
  it as well.
- Brushing armadillos and falling suspicious blocks were there already (VMC-043,
  VMC-031d), as was the trigger of the salvaged sherds, which opening the table
  fires.

## Differences from vanilla

- Brushes count from the last tick of the section, and the block looks at itself
  after its section's entities rather than among the scheduled ticks before them;
  both are the same tick.
- A `/setblock` that puts the same block with the `dusted` state it already shows
  keeps the brushes, one with another state forgets them; vanilla keeps both.
- Marker armour stands and thrown projectiles other than fireballs and shulker
  bullets do not end a use they come between.

## Client scenarios

1. `/setblock ~ ~-1 ~2 suspicious_sand{LootTable:"minecraft:archaeology/desert_well"}`
   and hold a brush on it: dust, a sound every half second, four looks of the
   block and an item rising out of the side brushed, after some five seconds sand
   and the item beside it. The brush wore by one.
2. Let go half-way: after two seconds the item sinks back and the block closes.
3. Brush stone: dust and sound, nothing else; look at the sky: the arm goes down.
4. A second player sees the arm brushing, hears it and sees the item come up.

## Reference

`BrushItem`, `BrushableBlock`, `BrushableBlockEntity`, `ProjectileUtil`,
`LivingEntity.updateUsingItem`, `LevelEvent` 3008.

## Checks

Stage `brushing` (6 kinds of looks, 300 blocks brushed and left alone over 72,402
ticks, all equal); `test/brushing_test.exs` (crash, another group, the find in the
section beside, covering up); `test/brushing_connection_test.exs`; the full suite.

In the client (M6 run 1, 24 December): dust, sound, the changing sand, the item coming up and sinking back, stone only dusted. PASS. What a second player sees is in [VMC-097f](../VMC-097f.md).
