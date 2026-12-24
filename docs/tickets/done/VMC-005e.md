# VMC-005e — Uses that did nothing

Status: Done
Milestone: M5
Depends on: [VMC-005d](VMC-005d.md), [VMC-034o](VMC-034o.md) (bottles at
cauldrons), [VMC-047a](VMC-047a.md) (redstone).

Many blocks and items ignored a player's hand: cake could not be eaten, pots took no
flowers, armour went on only through the inventory.

## What it does

- **Cake** is eaten a slice at a time and takes a candle; eating a candle cake drops the
  candle. **Flower pots** take a plant and give it back.
- **Cauldrons** take and fill buckets of water, lava and powder snow, and bottles.
  Washing takes the dye off armour, a pattern off a banner and the colour off a shulker
  box.
- **Redstone**: a hand turns a lone wire between cross and dot; a hit plays a note
  block; a use, a hit or a step (a mob's too) lights redstone ore, which goes dark by a
  random tick.
- **A dragon egg** jumps away from a use or a hit.
- **Glass bottles** fill at the water looked at, or with the breath of a dragon's cloud,
  which shrinks. A water bottle turns dirt to mud.
- **Armour and elytra** go on by a use and swap with what is worn. Every piece makes its
  sound when put on, by any means.
- **A spyglass** is held to the eye, seen and heard by others.
- The client's ping chart (F3) gets its answers.

## Decisions

- `Valimc.Blocks.HandUse` decides what a hand does to a block, without state. The
  section applies it to the block (`Valimc.World.Section.Hands`), the session to the
  hand (`Valimc.Player.Hand`). It replaces the separate path bottles took to a cauldron,
  which ignored the off hand and other blocks' rules.
- The wire and the note block are the redstone rules' own (`use_block`, `punch` in
  Rust), so what they power is updated as by any other change.
- A block hit is read again after its reaction, and the digging goes on at what is there
  then.

## Checks

The `hand_use` stage compares 39,921 uses with vanilla: every item on cakes, pots,
cauldrons and ore, and dyed, patterned and potion stacks on all their 93 states, with
either hand, creative and survival, hungry or full, and under water. It covers whether
the use ended, the block, the hand, what the inventory gained, sounds and statistics.
The `redstone` stage covers the wire and the note block. `hand_use_connection_test` and
`dragon_live_test` cover play.

## Left

- Replacing a piece of armour by the same item with other damage makes no sound: the
  session tells a new piece from wear by everything but its damage.
- A dragon egg jumps only within the sections of its group.
- Client: eat a cake with and without a candle; fill, empty and wash in a cauldron; pot
  a flower; hit a note block; walk over redstone ore; put on armour and an elytra by
  using them while a second player listens; look through a spyglass; take a dragon's
  breath.

In the client (M5 runs 3 and 4, 24 December), seen: a cake eaten and its candle dropped, a potted
poppy, a note, glowing ore, the spyglass.
