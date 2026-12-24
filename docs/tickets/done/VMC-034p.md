# VMC-034p — The stonecutter

Status: Done
Milestone: M6 (`VMC-097`)
Depends on: VMC-033i (the recipe table).

Before: a stonecutter is a block that does nothing. Clients are not told which
items the work blocks take, so they predict shift clicks wrongly.

After: a stonecutter opens its menu, shows what the stone in it can become, and
cuts it. A client gets the recipes it needs for that when it joins.

## Design

**The recipes it shows.** `update_recipes` carries the items each work block takes
(furnaces, campfires, smithing, brewing) and every stonecutting recipe in the
table's order. The client filters that list by the item in the slot and names a
recipe by its place in what is left, so the server must filter the same way. Both
come from the recipe table, built once into the packet's bytes. Brewing recipes
join the table for their sets; a stand still brews by its own facts until VMC-008a.

**The menu.** It is one of the workstation menus of `Player.Anvil`, as a loom is:
the stone is the player's menu input, saved with the player and given back when the
menu closes, and the result is derived by the click engine. The choice holds the
recipes shown and the index chosen. It starts over when another item comes into
the slot, not when its count or components change.

**Taking.** Each cut uses one stone, counts as crafted, reaches `recipe_crafted`
and makes the recipe known. A shift click counts only what found no room, which is
vanilla's own accounting. The sound plays at most once a tick.

Throwing all of a result (Ctrl+Q) goes on until the stone is gone, in steps of five
stacks. A loom and a cartography table stopped after five before; they go on now
too.

## Differences

None known. A stonecutter that shows the recipes of a data pack is VMC-008a's.

## Acceptance

- Random clicks and buttons with every stone, other items, full inventories and
  bundles leave what vanilla's `StonecutterMenu` leaves, count what it counts and
  name the recipes it names; the packet's bytes are vanilla's (stage
  `stonecutter`).
- Over a connection: joining sends the recipes, using the block opens the menu, a
  button chooses, a take changes the inventory, statistics and book, the
  player's file holds the stone in the slot, and closing gives it back (ExUnit).

Client: put stone in, pick a slab, take one by hand and the rest by shift click;
change the stone for deepslate; close with stone in the slot; listen for the saw.

Reference: 26.3 `StonecutterMenu`, `StonecutterBlock`, `RecipeManager`,
`SelectableRecipe`, `RecipePropertySet`, `ClientboundUpdateRecipesPacket`.

In the client (M6 run 1, 24 December): slabs by hand and by shift click, the changed list, the stone given back, the saw. PASS.
