# VMC-032c6a — Decorated pots and jukeboxes

Status: Done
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

## Result (December 11, 2026)

Holders. Pots and jukeboxes are owned entries of a new family, item holders
(`Valimc.Blocks.Holders`): `%{kind, slots, ...}` with the kind's own fields
beside one slot, a pot's `sides` (back, left, right, front item templates)
and a jukebox's `song` (`{song id, ticks}` or nil). The snapshot writes them
under tag 16, and `Containers.put_holder/5` changes them with or without a
revision bump (a song's tick count keeps it). Hoppers (`ItemTransfer`: a
jukebox takes one playable disc into an empty slot and gives it only to a
container with an empty slot), comparators (`Redstone.entry_signal`: a
jukebox's disc's `comparator_output`, a pot's fullness), the spill on
breaking and the lifecycle's retire and create treat them as containers.
Decorated pots stop being plain block entities.

Use. The `menu` call tries a holder use after shears: the owner checks the
grant as for any block use (sneaking with an item skips it), changes the
entry, the block and any drop in the one callback, and answers
`{:consumed, stack}` when the held stack gave one item, which the player's
session takes from that hand (`Placement.use_one/2`; creative keeps it).
A pot (`DecoratedPot.use/3`) takes one item when empty or holding the same
item and components below its stack size: wobble `POSITIVE` (block event
1), `block.decorated_pot.insert` at `0.7 + 0.5 × fullness` and seven dust
plumes. Otherwise the main hand wobbles it `NEGATIVE` with `insert_fail`;
an off hand passes. A jukebox (`Jukebox.use/3`) takes a disc when empty
(`has_record` set, level event 1010 with the song's network id); with a
record, the main hand pops the disc above the block (spread over 0.7,
`popOutTheItem`) and the song stops (1011). Anything else passes, so a
block in hand places against it.

Song. A jukebox phase follows the hoppers (`RegionData.jukeboxes/1`, in
simulated chunks): a playing song counts its ticks, sends a note particle
every 20 and stops 20 ticks after its length (`JukeboxSongPlayer`), the
disc staying. A jukebox whose `has_record` disagrees with its slot had a
hopper put a disc in or take it out, and starts or stops its song as
`setTheItem` would. A jukebox block removed stops the song (1011,
`setRemoved`); its disc pops out as on ejecting (`preRemoveSideEffects`).
Song lengths and outputs are generated (`priv/physics/jukebox_songs.json`).

Pot items. A pot stack with sides, contents or a name places
(`DecoratedPot.placeable_stack?/1`); the placement fill gives the new
entry the item's sides (the item's default is four bricks) and its first
stack. Breaking it spills the stack, and the player's loot gets the sides on
the pot item (`copy_components`) or, cracked, the sherds in place of the
dynamic drop's bricks (`ContainerSpills.loot/2`). Owned pots with sides or
an item send their update tag (`sherds`, `item`) in chunk packets, to the
placer after the acknowledgement and to every viewer on placement.

Oracle: `PotJukeboxOracle` drives the real `DecoratedPotBlock` and
`JukeboxBlock` on an Unsafe-built level: 2,000 random pot uses (held stack,
contents, hand, creative), 400 jukebox uses with their recorded random
draws (eject positions), and every disc played from insert to stop
(comparator output, note ticks, stop tick, note colours). `facts` writes
the song table. `check_pot_jukebox.exs` matches results, contents, held
stacks, events, pitches, drop positions and song timing. Stage
`pot_jukebox`.

Tests: `pot_jukebox_region_test.exs` (insert, stack, fail and off-hand
pass with their events; a pot placed from an item keeps sides and stack,
sends its update tag and drops both on breaking; a cracked pot's sherds; a
disc plays, ticks, reads on a comparator, ejects and ends on its own;
hoppers insert and extract a disc and the block follows; a broken jukebox
spills its disc and stops; contents through a restart).

Not done, against vanilla: a playing jukebox does not power redstone
(`ownSignal` 15, which needs the Rust signal model); projectiles do not
crack pots (projectiles react with no blocks yet); pick-block does not copy
a pot's sides; imported and generated pots and jukebox block entities stay
preserved (their uses are refused and they cannot be broken while they hold
data); a hopper that inserts and another that extracts in one tick play no
song in between. Client scenarios (M4 batch): fill a pot with one stack,
fail with another item, break it and collect the stack and the pot; place
a pot crafted with a sherd and see the sherd; play a disc, hear it stop on
its own, and eject one; feed a jukebox from a hopper and read it on a
comparator.

Seen on the client in M4's runs; [VMC-084](VMC-084.md#client-runs-item-1) says what was not.
