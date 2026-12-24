# VMC-051b — Writable and written books

Status: Done
Milestone: M5
Depends on: VMC-051a (text codec, `sign_update`'s bounds), VMC-032c6c (lecterns).

Before: books sit on lecterns, but nobody can write in one, sign one, open one
from the hand or copy one. Item text with click or hover events is refused, so the
books `/give` and maps use do not exist, and an item over 64 KiB is refused, which
is less than a full book.

After: books work as in vanilla: write and sign (`edit_book`), open from either hand
or a lectern, with the text resolved the first time, and copy in the crafting grid.

Scope: `ServerboundEditBookPacket` and its handler, `WritableBookItem`,
`WrittenBookItem`, `WrittenBookContent`, `BookCloningRecipe`, `open_book`, item text
with click and hover events, selectors, scores and object contents. Not here: the
other special recipes (VMC-033), a text filter service.

Design:

- `Valimc.Protocol.EditBook` decodes the packet: every length is checked before what
  it measures is read.
- `Valimc.Protocol.Books` is pure: a book's content replaced, signed and resolved.
  `Valimc.Player.Books` is the session's side.
- Resolving needs a command source, which lives above the player's context. The
  session handles `{:resolve_book, …}` after the use that asked for it, in the same
  mailbox order as a clicked sign's command.
- A lectern stores the book as it was placed and the player's session then hands it
  the resolved one (`Region.lectern_book/4`), which the owner takes only while the
  same book lies there.
- `Valimc.Menus.SpecialRecipes` holds the recipes that read their ingredients: a
  result and what stays in each cell. Tipped arrows move there. VMC-033 adds its
  recipes to its list.
- `Valimc.Text.Codec` accepts on items what vanilla's codec accepts. What a client
  would fail to decode is refused, since that disconnects it.
- One item may be as large as what holds it: 1 MiB for an inventory or a container.

Acceptance:

- The oracle's `edit_book` payloads, stored books, resolved books and crafting grids
  match vanilla.
- A property covers the decoder; malformed payloads disconnect, as in vanilla.
- A signed book survives a chest, a lectern and a restart.
- An unresolved book opened from the hand or put on a lectern shows resolved text.
- What does not fit an inventory's or container's byte budget is refused without
  ending the session or the region.

Reference: 26.3 `ServerGamePacketListenerImpl.handleEditBook`,
`ServerboundEditBookPacket`, `WrittenBookContent`, `WritableBookContent`,
`Filterable`, `ServerPlayer.openItemGui`, `LecternBlockEntity.resolveBook`,
`BookCloningRecipe`, `ResultSlot.onTake`, `ClickEvent`, `HoverEvent`,
`ObjectContents`.

## Result (December 23, 2026)

Writing. `edit_book` names a hotbar slot or the off hand, at most 100 pages of 1,024
UTF-16 units and a title of 32. Malformed UTF-8 reads as Java reads it; anything past
a limit disconnects. The slot must hold an item with writable content, whichever item
that is. Signing turns the stack into a written book by the player, an original with
resolved pages, and keeps its other components.

Opening. Using a written book in either hand sends `open_book`. A book not resolved
yet is resolved first, as the player; one put on a lectern as the player with a game
master's permissions at the block. A page that fails keeps its text. When a page grows
past 32,767 characters the whole book keeps its own. Either way it is resolved once.

Copying. One written book, an original or a first copy, and one to eight books and
quills give that many copies, a generation further, with the book's other components.
The written book stays in its cell, in crafters too, and joins the stack it came from.

Item text. Click and hover events, selectors, scores, sprites and player heads are
accepted wherever an item holds text: names, lore, book pages and sign lines. Texts
compare by vanilla's meaning. What vanilla's codec refuses is refused: addresses that
are not `http` or `https`, unknown items, entities, dialogs and names. Commands and
stored signs read text through the same codec, so they refuse it too. A text decodes
in time linear in its size, however it nests.

Sizes. An item, an inventory or a container may take 1 MiB on the wire (64 KiB and
512 KiB before). A box full of books drops as one item. Text the server writes may
take 2 MiB, so that a chat hover can show such an item. An entity over the spawn
budget alone no longer holds back the entities after it.

Oracle: stage `books` (`BookOracle`, `check_books.exs`): 6,000 texts and 13,503 pairs
of them, 2,000 stored books, 4,000 `edit_book` payloads, 1,500 resolved books and
3,000 crafting grids. Stage `signs` now places sign items with click events, selectors
and scores. Stage `text` now holds selectors, click events, and arrays as arguments and
shadows; SNBT prints NaN and the infinities as Java does.

Tests: `book_connection_test.exs` (written, signed, opened, resolved with a selector in
the hand and on a lectern, and there after a login), `codec_property_test.exs` (the
decoder), `menu_click_test.exs` (the book that stays in the grid),
`shulker_box_region_test.exs` (a box full of books, and one too full),
`item_components_test.exs` (nesting).

Not done, against vanilla:

- Pages with NBT contents, and dialogs written out in place, are refused on items.
  Vanilla resolves the first (VMC-053's `/data`) and shows the second.
- An item hovered over in a text may itself hover over one more item, not further.
- One text takes at most 128 KiB and 8,192 tags. Vanilla's page is bounded by its
  32,767 characters alone.
- An edit that takes the inventory past 1 MiB is undone and the client shown the old
  book. Vanilla has no such limit, and disconnects a player whose items no longer fit a
  packet. About three books full of three-byte characters reach it, or 35 of 30 KiB.
- A book is resolved in the message after its use. A lectern holds the unresolved text
  for that moment, and keeps it if the server stops then.
- An edit from a dead player is ignored. Vanilla applies it when the inventory is kept.
- There is no text filter service, so a book never gets a filtered text of its own.

Client scenarios (M5 batch):

1. Write three pages in a book and quill, close it, open it again, and write in one
   held in the off hand.
2. Sign a book: its title, author and "Original" show in the tooltip. Open it.
3. Copy it with two books and quills, then copy a copy; a copy of a copy does not
   copy. Shift-click the result. The original stays in the grid.
4. Put a signed book on a lectern, turn its pages with a comparator beside it, and take
   it back.
5. `/give` a written book with a page that names `@s`, one with a link and one with a
   command. Open each; the name is the player's.
6. Put written books in a chest and a shulker box, reconnect and read them.

In the client (M5 runs 3 and 4, 24 December), seen: three pages kept, a signed book, its copy with
the original left in the grid, and pages turned on a lectern.
