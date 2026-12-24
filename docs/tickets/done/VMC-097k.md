# VMC-097k — What lies loose meets the blocks it is in

Status: Done
Milestone: M6
Depends on: [VMC-097h](VMC-097h.md).

Items, experience orbs, lit TNT and falling blocks collide with blocks, and otherwise
pass through them as if they were air. A soul sand bubble column does not lift an item, so an item
elevator does not work. Cobwebs, honey, slime, beds, powder snow and berry bushes do nothing to
them. An item inside a block stays there, where vanilla pushes it out. Water does not
push TNT, so a TNT cannon does not fire.

**The kernel** (`Entity.move`, `Entity.applyEffectsFromBlocks`)
- The four share one mover: collision, bounce, the speed of the block below, what holds
  them back, bubble columns, honey, how far they fell.
- An item or orb inside a block goes through it towards the nearest open side
  (`moveTowardsClosestSpace`).
- TNT is pushed by currents.

**What others see and hear**
- The splash when one lands in water, the slide down honey, the bounce, the bubbles at
  the top of a column.
- Redstone ore lights up under them.

**Falling blocks**
- An anvil's damage counts the whole fall, its last tick included, and what it lands on:
  a bed halves it.
- Concrete powder faster than a block a tick hardens at the surface of the water it
  passed.

Acceptance:

- A stage compares ticks of all four with vanilla's among random blocks.
- In a region: an item rises in a column, TNT lights ore, fast powder hardens on top of
  deep water.
- The cost of an item's tick is measured before and after.

Reference: 26.3 `Entity`, `ItemEntity`, `ExperienceOrb`, `PrimedTnt`,
`FallingBlockEntity`, `BubbleColumnBlock`, `HoneyBlock`, `ShelfMushroomBlock`,
`InsideBlockEffectApplier`.

Client: an item elevator; an item thrown into a cobweb; a TNT cannon.

## Result

- `physics::loose` holds the mover, `World.Loose` what it shows. The stage `loose_bodies`
  finds 90,312 ticks equal to vanilla's, and replaces `item_travel` and `tnt_travel`.
- An item's tick costs 1.22 µs on dry ground, from 1.19 before, and 1.64 µs in water,
  from 1.52 (`bench/physics_kernel.exs`, 256 items, median).
- Particles were named from a list of ten types, so an arrow in the open top of a bubble
  column stopped its section (in play since VMC-097h). Every type is known now.
- A TNT or falling block saved in the air keeps whether it is wet and what holds it back;
  those saved before load with neither.

Differences kept: how far an item has fallen and what holds it back are not saved, so
both start anew after a restart. An item loaded in water splashes once.

In the client (M6 run 2, 24 December): an item raised by bubbles, one hanging in a cobweb, a boat shaken and thrown up. PASS. Lit TNT beside another slid a few blocks along the ground, which is what vanilla's friction leaves of the push.
