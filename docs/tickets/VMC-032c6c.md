# VMC-032c6c — Lecterns

Status: Planned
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
