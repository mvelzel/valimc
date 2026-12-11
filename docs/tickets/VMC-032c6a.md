# VMC-032c6a — Decorated pots and jukeboxes

Status: Planned
Milestone: M4
Parent: [VMC-032c6](VMC-032c6.md).

Two blocks that hold one stack and change it by use, without a menu.

- **Decorated pot** (`DecoratedPotBlock`, `DecoratedPotBlockEntity`):
  - A use with an item adds one of it when the pot is empty or holds the
    same item below its stack size.
  - Each use wobbles the pot (block event 1, `POSITIVE` or `NEGATIVE`) and
    plays `block.decorated_pot.insert` or `insert_fail` with its pitch
    rule.
  - Breaking it drops its contents, and its sherds or bricks by the block
    loot. A projectile cracks it.
  - The pot keeps its sherds (`pot_decorations`) and its item through a
    pick and a placement.
- **Jukebox** (`JukeboxBlock`, `JukeboxBlockEntity`):
  - Using a disc inserts it and starts its song (level event 1010 with the
    song's id). A use on a full jukebox ejects the disc above it.
  - The song ends after its length (`JukeboxSongPlayer`), and `has_record`
    shows on the block.
  - A comparator reads the song's output. Hoppers insert and extract discs.

Both are owned single-stack entries. A use commits the block entity, the
held stack and any drop in one owner transaction.

Acceptance: the oracle's use traces (counts, events, sounds), the jukebox
song timing, and contents surviving a restart. Client scenario (M4 batch):
fill a pot and break it, play and eject a disc.
