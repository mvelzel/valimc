# VMC-005d — Picking blocks, and the item of a block that holds data

Status: Awaiting client
Milestone: M5
Depends on: [VMC-043f](VMC-043f.md) (picking a mob), [VMC-051a](VMC-051a.md),
[VMC-032c5](done/VMC-032c5.md).

The pick button did nothing on a block. And a block took only a few kinds of data
from its item: a patterned banner, a head with a profile, a named enchanting table or a
locked chest could not be placed, and an imported one could not be broken.

## What it does

- **Picking a block** (`handlePickItemFromBlock`): the item in the inventory comes to
  the hand, or a player with infinite materials gets a new one, with the block's data
  when they hold Ctrl. Picking a boat, a raft or an end crystal works like picking a mob.
- **Placing**: every block item places, whatever its components.
  `minecraft:block_state` turns the block, `minecraft:block_entity_data` loads into its
  block entity (some types only for an operator in creative mode), and the components
  the type keeps as its own fields replace what is there.
- **Breaking**: the block's loot copies from its compound what its table says
  (`copy_components`): a banner's patterns, a head's profile and sound, names, also when
  the block loses its support or blows up. A locked container spills its contents.
- A named enchanting table's screen has its name.

## Decisions

- One module (`Valimc.Blocks.BlockData`) maps the components of every block entity type
  to the fields of its compound, both ways. Placing, picking and loot all use it, so a
  placed block starts as an imported one does, through the same reader. It replaces the
  separate fills for shulker boxes, pots and names in the placement transaction.
- `Valimc.World.Section.BlockData.tag/2` gives any block's compound, owned or preserved.
  The block commands of VMC-053q should use it.
- The item of each state is a generated fact (`priv/registry/clone_items.json`).

## Checks

The `block_data` stage compares the item of all 35,723 states, and 4,000 random block
items: the state and compound after placing, the components loot copies, and the picks
with and without data. `pick_connection_test`, `named_container_region_test`,
`shulker_box_region_test` and `pot_jukebox_region_test` cover play.

## Left

- A container drops components it keeps but nothing reads (its lore, custom data); a
  pick of it with data has lost them.
- A locked container opens for nobody yet, with the right key either, and a locked
  shulker box or a hive with bees still can't be broken (hives:
  [VMC-096](VMC-096.md)'s 043j).
- Picking a player with data prints nothing (`/fetchprofile`).
- Client: pick blocks, walls' torches and signs, a chest with Ctrl; place and break a
  patterned banner and a player head.
