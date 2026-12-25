# VMC-054c — Structure blocks and jigsaw blocks

Status: Awaiting client
Milestone: M7
Depends on: VMC-053r2, VMC-053r5.

Structure blocks save a box of the world as a structure and place one; jigsaw blocks join
pieces of a pool. Before, both could be placed only by command and did nothing, and
`/place template` knew no structures but those of the packs. After:

- An operator in creative mode places both and opens their screens. What a screen sends is
  kept, shown to others and done: save, load, detect the size between corners, and
  generate from a jigsaw. From anyone else it is passed over.
- A structure is saved in `generated/NAMESPACE/structure/PATH.nbt` of the world, vanilla's
  own file: a file of either server is read by the other.
- Power makes a structure block save (in memory only), load or let its structure go.
- `/place template` and `/place jigsaw`, structure blocks and jigsaw blocks use one
  placement, and the world's own structures go ahead of the packs' in all four.
- Structures keep their entities, turned and mirrored with them.

Acceptance:

- The buttons, the power and the files are those of vanilla's server, compared block by
  block in every rotation and mirror.
- Every vanilla template goes through ValiMC's reader and writer unchanged.
- A hostile packet or file can neither crash a group nor claim much memory.

Reference: 26.3 `StructureBlock(Entity)`, `JigsawBlock(Entity)`, `StructureTemplate`,
`StructureTemplateManager`, `TemplatePathFactory`, `JigsawPlacement.generateJigsaw`,
`ServerGamePacketListenerImpl.handleSetStructureBlock`, `handleSetJigsawBlock` and
`handleJigsawGenerate`.

## Decisions

- **The group keeps the block, a command does the work.** A box may span groups, so a
  button runs as a command of the player and power goes to the runner of the group's
  command blocks. A structure is therefore placed shortly after the press or the pulse.
- **One owner of the files** (`Worldgen.OwnTemplates`): it reads a file when it is first
  asked for, keeps at most 1,024 structures, writes a file whole or not at all, and never
  leaves the folder. A file holds at most 16 MiB packed and 128 MiB unpacked.
- **The generator takes a structure as one more template**, in the form it reads the
  packs' in, so rotations, processors and jigsaws are the ones the generator is checked on.

## Other than vanilla

- The world's own structures are used where one is placed by hand, not by the generation
  of new chunks.
- Files saved before 1.21.11 are refused; vanilla upgrades them.
- Placing changes the shapes of the blocks at its edge, but sends no neighbour updates:
  redstone beside a new structure waits for its next update.
- A structure block does not load chunks. Where the box or its place is not loaded, saving
  fails and loading places nothing.
- The yaw saved with an item frame is the one of the side it hangs on; vanilla saves the
  turned number it had (-450 for 270). Neither server reads it back.

## Checks

Stage `structure_files` puts vanilla's templates through the reader and writer;
`command_scripts` has `structure_blocks.txt` with the buttons, power, files and
placements. `test/builder_block_connection_test.exs` has the packets.

## Client scenarios

1. As an operator in creative mode: `/give @s structure_block`, place it, use it. Its screen
   opens. Choose Save, name it `test`, give a size and offset: the box is drawn, with "show
   invisible blocks" air and structure void too. SAVE says that it was saved.
2. A second one on Load, `test`: LOAD first shows the box, then places the structure.
   Rotation and mirror turn the box and what is placed.
3. Corner blocks named `test` at two corners and DETECT on the save block: the box fits
   between them.
4. A jigsaw block with pool `minecraft:village/plains/town_centers`, target
   `minecraft:bottom`, levels 3, GENERATE: a small village stands there. With "keep
   jigsaws" the jigsaw blocks stay.
