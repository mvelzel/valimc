# VMC-054d — The debug stick, and data asked for with F3+I

Status: Done
Milestone: M7
Depends on: VMC-053q5. Slice 054d of [VMC-098](../VMC-098.md).

Two tools of an operator did nothing: the debug stick, and copying the data of a block or an
entity with F3+I.

- **The debug stick** in the hand of a creative operator: a hit selects the next property of
  the block, a use gives that property its next value, both backwards while sneaking. The
  stick remembers a property for each kind of block (`debug_stick_state`). What it did
  shows above the hotbar.
- **F3+I**: `block_entity_tag_query` and `entity_tag_query` are answered with `tag_query` for
  whoever is a gamemaster. Anyone else gets no answer.

Acceptance:

- Only the block that was used changes: nothing beside it is told, no shape is
  updated and nothing falls, as with vanilla's flags 18.
- The stick never breaks a block, whoever holds it.
- A question costs a player who may not ask nothing beyond reading the packet.

Reference: 26.3 `DebugStickItem`, `DebugStickState`, `ServerGamePacketListenerImpl`
(`handleBlockEntityTagQuery`, `handleEntityTagQuery`), `Item.canDestroyBlock`.

## Decisions

- The stick's change is a block edit of its own kind (`:known_shape`) in the rules' engine, so
  that it takes the same way into the world and to the clients as every other.
- A question runs in the session's queue of commands, as its answer lies with the owner of the
  block or the entity: it waits its turn there and holds nobody else up.
- An answer past what a client reads is sent empty.

Found on the way and put right: a creative player's sword, mace and trident broke blocks,
which vanilla's do not.

## Checks

`test/debug_stick_connection_test.exs`: the stick in play between two fences, and both
questions, also from a player who may not ask.

## Client scenarios

1. As a creative operator, `/give @s debug_stick`. Hit an oak stair several times: the line
   above the hotbar names `facing`, `half`, `shape`, `waterlogged` in turn. Use it: the stair
   turns. Sneak: both go the other way. Hit stone: it says that stone has no properties.
2. The same in survival: nothing changes, and the block cannot be mined.
3. Look at a filled chest and press F3+I: the chat says that server-side block data was
   copied, and the clipboard holds a `/setblock` with the chest's items. The same at a cow.

Client runs of M7 (2026-12-26), all passed: the debug stick turns properties, and F3+I copies a
block's and an entity's data.
