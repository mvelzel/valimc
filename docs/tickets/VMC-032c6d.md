# VMC-032c6d — Campfires

Status: Planned
Milestone: M4
Parent: [VMC-032c6](VMC-032c6.md).

A campfire cooks four items at once (`CampfireBlock`,
`CampfireBlockEntity`).

- A use with a `campfire_cooking` input puts it in the first free slot,
  facing-ordered, with its cooking time.
- Lit campfires advance each slot per tick and drop the result above the
  campfire when it is done.
- Unlit campfires count back down.
- Water, a shovel or a splash potion puts it out and drops nothing. Breaking
  it spills the items.
- The smoke particles and the crackle are client-side; the server sends
  the entity's item update.

The four slots and their progress are an owned entry and tick with the
section.

Acceptance: the oracle's cooking traces for every recipe, put out and lit
again; items through a restart. Client scenario (M4 batch): cook four
items on a campfire and put it out mid-cook.
