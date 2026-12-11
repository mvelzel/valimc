# VMC-032c6b — Chiseled bookshelves and shelves

Status: Planned
Milestone: M4
Parent: [VMC-032c6](VMC-032c6.md).

Blocks whose slot is chosen by where the face is hit.

- **Chiseled bookshelf** (`ChiseledBookShelfBlock`, `ChiseledBookShelfBlockEntity`):
  - Six book slots, chosen from the hit position on the front face
    (`getHitSlot`).
  - A use with a book inserts it; an empty-handed use takes it.
  - `slot_N_occupied` shows each slot, with `block.chiseled_bookshelf.insert`
    and `pickup` sounds (enchanted books have their own).
  - A comparator reads the last slot touched. Hoppers move books.
  - Breaking it spills the books.
- **Shelf** (`ShelfBlock`, `ShelfBlockEntity`):
  - Three item slots, chosen by the hit position.
  - A use swaps the held stack with the slot.
  - A powered shelf swaps the whole hotbar row with the connected shelves
    (`side_chain`).
  - The sounds, comparator output and spill on breaking follow the
    entity.

Each is an owned entry with its slots. A use commits the slot and the
player's hand together.

Acceptance: the oracle's hit-slot, use and comparator traces; contents
through a restart. Client scenario (M4 batch): fill and empty a chiseled
bookshelf and a shelf row.
