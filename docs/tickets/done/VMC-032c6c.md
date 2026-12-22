# VMC-032c6c — Lecterns

Status: Done
Milestone: M4
Parent: [VMC-032c6](VMC-032c6.md).

A lectern holds one book (`LecternBlock`, `LecternBlockEntity`).

- A use with a writable or written book puts it on the lectern
  (`has_book`). An empty-handed use opens the `lectern` menu on the
  current page.
- The menu's buttons turn pages or take the book (`LecternMenu`).
- Turning a page sends a redstone pulse (`powered` for two ticks).
- A comparator reads the page's progress through the book.
- Breaking the lectern drops the book.

The book and page are an owned entry. Taking the book commits the entry
and the inventory together.

Acceptance: the oracle's menu, button, pulse and comparator traces; the
book and page through a restart. Client scenario (M4 batch): place a book,
turn pages with a comparator wired, take the book.

## Result (December 11, 2026)

Entry. A lectern is an item holder (`Valimc.Blocks.Holders`, VMC-032c6a)
of one book slot and `page`, written under the holders' tag 16; until now
a placed lectern was refused as an unsupported block entity. Its block
entity is no container, so hoppers skip it. Anvil import owns a lectern
whose compound holds only `Book` and `Page` (the page clamped as
`loadAdditional` does), and generation leaves a village's empty lectern
fresh rather than preserved, so a book goes on it. Export writes `Book`
and `Page`. Owned holders now export their own fields (a pot's `sherds`
and `item`, a jukebox's `RecordItem` and song ticks, a bookshelf's
`last_interacted_slot`, a shelf's `align_items_to_bottom`) instead of a
bare `Items` list.

Use (`Lectern.use/3`). A book from `#minecraft:lectern_books` goes on a
lectern without one (one item, creative keeps it), opened at page 0, with
`has_book`, unpowered, and `item.book.put`. A main-hand use of a lectern
with a book opens the `lectern` menu (type 17) through the container menu
path: its one slot shows the book and data slot 0 the page; views refresh
when the page moves and stay open through the lectern's state changes. The
menu needs a book with writable or written content (`hasBook`). Any other
main-hand use with an item consumes the click; an empty main hand and the
off hand pass.

Buttons (`Lectern.button/3`, `container_button_click`, owner-side). 1 and
2 turn back and on, 100 and up jump, each clamped as `Mth.clamp(page, 0,
count - 1)` (-1 for a book without pages, as vanilla); a moved page pulses
the lectern through the rules' existing `{:page, position}` action
(`powered` for two ticks, level event 1043, the blocks below updated). 3
takes the book for a player who may build: entry, block and inventory
change in one owner call; the book goes into the inventory or is thrown,
and the menu closes for every reader. Spectators' buttons are ignored. A
comparator reads `floor(progress × 14) + 1` (float32). Breaking the
lectern drops its book a quarter block towards its front, on top, with
the default pickup delay (`preRemoveSideEffects`).

Oracle: `LecternOracle` drives the real `LecternBlock`,
`LecternBlockEntity` and `LecternMenu` on an Unsafe-built level: 1,500
uses (with and without a book, held stacks, hands, creative), 2,000 button
clicks over books of 0 to 12 pages, writable, written, default or without
content, by players who may build or not, and 600 comparator readings.
`check_lectern.exs` matches outcomes, menus opened, books and pages,
states, hands, sounds, pulses, ticks and level events. Stage `lectern`.

Tests: `lectern_region_test.exs` (a book goes on, the menu opens, pages
turn, pulse and clamp, a comparator reads the page, adventure cannot take
and survival takes; hoppers leave it alone; breaking drops the book;
book and page through a restart), `lectern_connection_test.exs` (tcp: the
screen with the book and page, a page button the view follows, taking the
book closes the screen and fills the inventory), `anvil_block_entity_test`
(the holders' saved fields).

Not done, against vanilla: written books are not resolved on placement
(`WrittenBookContent.resolveForItem`: selectors and scores in their text
stay as stored); a lectern item carrying a `Book` in its block entity data
places empty; a book without writable or written content opens no menu
(vanilla opens one that closes on the next tick); taking the book within
two ticks of a page turn updates the blocks around the one below at the
pulse's end, not at once; an imported lectern without a book keeps page 0
where vanilla's load clamps it to -1 (unobservable: no menu, signal 0, a
placed book resets it, nothing saved). `anvil_content` compares the
imported page of a lectern with a book. Client scenarios (M4 batch): put a book and
quill and a written book on a lectern, read pages with the arrows, watch a
comparator and a redstone line below follow, take the book back; place a
book on a village lectern; break a lectern holding a book.

Seen on the client in M4's runs; [VMC-084](VMC-084.md#client-runs-item-1) says what was not.
