# VMC-051a — Signs and hanging signs

Status: Done
Milestone: M5
Depends on: VMC-029d (placement), VMC-021e (preserved block entities).

Before: a player places blank signs and hanging signs, and imported or generated
ones show their text, but nobody can write on one, dye it, wax it or click it. A
use of a sign with text is refused, a sign item with text does not place, and a
sign put in another sign's place keeps the old text.

After: signs work as in vanilla. Placing one opens its editor, a use opens the
side the player faces, and dyes, ink, glow ink and honeycomb apply to that side.
Clicked commands run with the sign's permissions.

Scope: `SignBlock` and its four forms, `SignBlockEntity`, `SignText`, the
`SignApplicator` items, `open_sign_editor` and `sign_update`. Placement and support
rules exist already (VMC-029d). Not here: dialogs, a text filter service, game
events and statistics (their own slices).

Design:

- A sign's text is its preserved compound in the section
  (`Valimc.World.BlockEntities`), in the form vanilla saves; a blank sign a player
  placed has none until it is written on. Chunk packets, updates, export and
  checkpoints already read that compound.
- `Valimc.Blocks.Sign` is pure: it reads and writes the compound and decides a use.
  `Valimc.World.Section.Signs` applies it in the block's owner.
  `Valimc.Player.Signs` is the session's side.
- The editor allowed to write is kept beside the compounds and never saved. The
  group's tick lets it go once the player is out of reach or gone, as the block
  entity's tick does.
- A block entity goes when its block changes, not only when its type does
  (`LevelChunk.setBlockState`), except where vanilla keeps it.

Acceptance:

- The oracle's uses (sides, items, modes, waxed signs, another editor, click
  events), edits (allowed editor, waxed, formatting codes, styles kept) and loaded
  signs match vanilla.
- `sign_update` is bounded before it is decoded; malformed ones disconnect, as in
  vanilla. A property covers the decoder.
- Two players at one sign: only the allowed editor's text is written.
- Text, colours and wax last through a restart; the editor does not.
- A sign put in another sign's place starts blank.
- A sign edited while its group moves is written once or not at all.

Reference: 26.3 `SignBlock`, `StandingSignBlock`, `WallSignBlock`,
`CeilingHangingSignBlock`, `WallHangingSignBlock`, `SignBlockEntity`, `SignText`,
`DyeItem`, `InkSacItem`, `GlowInkSacItem`, `HoneycombItem`,
`ServerGamePacketListenerImpl.handleSignUpdate`, `ServerPlayer.openTextEdit`,
`BlockEntity.applyComponents`, `LevelChunk.setBlockState`.

## Result (December 23, 2026)

Uses (`Sign.use/3`). Either hand's dye, ink, glow ink or honeycomb goes into the
side the player faces when the sign is not waxed, nobody else edits it, the player
may build and it changes something; dyes and inks need text there. Then, for the
main hand, a waxed sign takes the use with its sound, a line with a click event
takes it, and a side of plain text opens its editor. What is left passes on to the
held item, so a hanging sign goes under or beside another one. The side comes from
vanilla's table `atan2` and float angles, exact on the boundary between sides.

Clicks. Only the lines' own click events count, not their siblings'. On an
operator's sign (`allow_op_features`) commands run as the player, from the block's
centre, silently, with a game master's permissions, in the player's command queue.
On any other sign the player is told that click actions are disabled.

Editing. `sign_update` holds at most four lines of 384 UTF-16 units; malformed
UTF-8 reads as Java reads it, formatting codes are stripped, and each line keeps
the style of the one it replaces. The owner writes it only from the player whose
editor is open, once. That player is forgotten when it leaves the dimension or
stands over four blocks past its reach, when the sign's block changes and when the
section is loaded. `Wire.take_string` counts UTF-16 units too, no longer graphemes.

Data. Signs save and send vanilla's own form. What does not decode in a stored sign
is dropped as vanilla drops it: a style field, a colour, or the whole side when a
line's contents fail. Sign items with text, wax or other components place, and an
operator's `block_entity_data` decides `allow_op_features`.

Replacing. Any block entity now goes when its block becomes another one, except in
the copper chest and copper golem statue families, and when it was put ahead of its
own block (an end gateway's).

Oracle: stage `signs` (`SignOracle`, `check_signs.exs`): every sign state, 1,500
stored signs, 12,000 uses, 4,000 `sign_update` payloads and 2,000 placed items.
Placement and support of all four forms are in the `placement` and `support` stages.

Tests: `sign_region_test.exs` (two players at one sign, a replaced sign, a moved
section, a restart), `sign_connection_test.exs` (placing, editing and an operator's
command over TCP), `codec_property_test.exs` (the decoder).

Not done, against vanilla:

- `show_dialog` opens nothing, since ValiMC has no dialogs. The use is taken.
- A clicked command runs in the player's command queue, after the use, not inside
  it. Past eight waiting commands the player is told there are too many.
- An operator's sign is not resolved again when it is placed: selectors and scores
  in its lines stay as they are. Vanilla resolves them when a loaded level reads the
  sign, which for ValiMC would be `/setblock` or `/data` with block data (both
  VMC-053).
- There is no text filter service. Filtered lines of an import are kept, but the
  server reads the raw ones for every player.
- The block change game event is missing (VMC-051e).

Client scenarios (M5 batch):

1. Place an oak sign, a wall sign, a hanging sign under a block and one on a wall.
   Each opens its editor. Write on both sides, leave, and read them again after a
   reconnect.
2. Dye a side, make it glow with glow ink and stop it with ink. Wax the sign, then
   try to edit it: it only makes a sound.
3. Two players at one sign: the second one's use does nothing while the first types.
4. Put a hanging sign under another hanging sign, and one beside a wall hanging sign.
5. As an operator, give a sign whose first line runs a command, wax it and click it.
6. Replace a written sign by another wood's with `/setblock`: it is blank.

In the client (M5 runs 3 and 4, 24 December), seen: ground, wall and hanging signs with four
lines, text on the back, dye, glow ink, and a waxed one that opens no editor.
