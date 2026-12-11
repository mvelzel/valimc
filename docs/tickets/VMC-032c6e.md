# VMC-032c6e — Crafters

Status: Planned
Milestone: M4
Parent: [VMC-032c6](VMC-032c6.md).

A crafter is a 3×3 grid that crafts on a redstone pulse
(`CrafterBlock`, `CrafterBlockEntity`, `CrafterMenu`).

- The `crafter_3x3` menu disables and enables slots by clicks on empty
  slots, and shows the `triggered` data slot.
- A rising redstone edge sets `triggered` and schedules a craft four ticks
  later. The craft uses the grid's recipe and ejects the result in the
  facing direction, or into a container there. Remainders stay in the
  grid.
- A craft plays level event 1049 and the dispense particles (2010) on
  success, or 1050 on failure.
- Hoppers fill the least-filled enabled slot, as vanilla's smart
  distribution does.
- Breaking it spills the grid.

The grid, the disabled slots and the triggered flag are an owned entry.
A click is a container transaction, as a chest's is.

Acceptance: the oracle's menu, slot-toggle, craft and ejection traces;
contents through a restart. Client scenario (M4 batch): set up an
auto-crafter fed by a hopper and pulse it.
