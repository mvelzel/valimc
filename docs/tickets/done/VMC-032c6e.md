# VMC-032c6e — Crafters

Status: Done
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

## Result (December 11, 2026)

`Valimc.Blocks.Crafter` holds a crafter's rules over its owned entry
`%{kind: :crafter, slots, disabled, ticks}`: nine grid stacks, the disabled
slots as a mask and `crafting_ticks_remaining` (snapshot tag 11). The
`triggered` data slot is the block state's `triggered`, which vanilla keeps
equal to the block entity's flag. `set_slot_state` changes only an empty
slot (`slotCanBeDisabled`); `can_place?` is `canPlaceItem`'s smart
distribution, which hoppers and droppers insert through
(`ItemTransfer.can_place?`); `signal` counts filled or disabled slots for
comparators; `craft` takes the crafting table's recipe for the grid
(`Valimc.Menus.Crafting`), shrinks every filled slot by one and returns the
result and the recipe's remainders; `tick` counts the six crafting ticks
down and clears `crafting`.

Redstone: the rules engine has a crafter component (`CrafterBlock.
neighborChanged`): a rising edge sets `triggered` and schedules the craft
four ticks later, a falling one clears `triggered` and `crafting`; a crafter
placed beside power triggers at once. The tick reports the crafter as
dispensed and its owner crafts (`dispenseFrom`): the block shows
`crafting`, the result and then each remainder go into the container in
front (one item at a time into a crafter), a sibling section's or a joined
chest's included, and what does not fit spawns out of the front with level
events 1049 and 2010; without a recipe, 1050. The crafting countdown runs
with the cooking batch, which ends `crafting` with the entry change. A
redstone change keeps the crafter's open menus and sends their data slots.

Menu: `crafter_3x3` (window type 7) over the grid, the inventory and slot
45, the result the grid would craft. Disabled slots refuse every click
(`CrafterSlot.mayPlace`); shift-clicks route as `CrafterMenu.
quickMoveStack`. `container_slot_state_changed` toggles a slot through the
owner as a container click, so every viewer sees the new grid and data
slots, as `setSlotState` does. Breaking a crafter spills its grid; a named
one keeps its name. Anvil import owns a crafter (items, ticks, the disabled
slots that are empty, a name) and export writes them back with `triggered`
from the block state; generated crafters with contents stay kept.

Oracles: `CrafterOracle craft` runs 4 scripts (33 steps) through a real
`CrafterBlockEntity` and `CrafterBlock.dispenseFrom`: crafts into a hopper
in front, out of the front, into a full hopper with a remainder, from a
grid without a recipe, slot toggles on empty and filled slots, 25 hopper
inserts with disabled slots, and `serverTick`'s countdown. The check
replays them and matches the grid, disabled slots, signal, ticks, crafting
state, spawned items, level events and the front hopper at every step.
`CrafterOracle clicks` records 1,536 pickups, shift-clicks and swaps in a
real `CrafterMenu` with disabled slots; the check plans each with the click
engine and matches vanilla, and the window type. `RedstoneOracle` now names
the crafter component; `AnvilContentOracle` imports and exports a crafter
with a disabled slot and crafting ticks.

Tests: `crafter_region_test.exs` (toggles, smart distribution, crafts with
a remainder, the snapshot round trip; in an owner, a pulse crafts into the
chest in front and then out of the front, `crafting` clears, an empty grid
crafts nothing, the menu opens, toggles and refuses disabled slots, and
breaking spills the grid).

Checks: `cargo test -p valimc_core` (238) and the affected suites
(crafters, containers and their lifecycle, spills, cooking and brewing,
hoppers, droppers, redstone, pistons, menus, Anvil, placement and the
placement connection, pots, jukeboxes and bells; 140 tests) pass, and `check_vanilla.py --changed
origin/main --skip-tcp --regen` passes its 151 stages (among them
`crafter_craft`, `crafter_click`, `redstone`, `anvil_content`, `hoppers`
and `placement`).

Deviations and gaps: the ticket's "remainders stay in the grid" is not
vanilla's behavior: `dispenseFrom` ejects them after the result, and so
does ValiMC. The crafter crafts what the crafting table does: special
recipes (fireworks, map and book copies, banner and shield patterns, dyed
armour, repairs, suspicious stew, decorated pots) are not crafted.
Container entities in front (minecarts with chests or hoppers) take
nothing; the result spawns instead. A clicked result slot is refused and the
window resent (vanilla ignores the click). `triggered` in a block entity's
NBT that disagrees with its block state is not kept. The
`crafter_recipe_crafted` advancement trigger is not modelled.

Client scenarios (M4 batch): place a crafter, open it and disable and
enable slots; fill it by hand and from a hopper above and see the hopper
spread items across the enabled slots; pulse it with a button and collect
the crafted item in front, then into a chest in front; watch the
triggered indicator in the open menu while powering it; read its signal
with a comparator; break it and collect its grid.

Seen on the client in M4's runs; [VMC-084](VMC-084.md#client-runs-item-1) says what was not.
