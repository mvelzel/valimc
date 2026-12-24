# VMC-008a — Recipes from data packs

Status: Done
Milestone: M6 (`VMC-097`)
Depends on: VMC-033j (every crafting recipe), VMC-034p (the stonecutter),
VMC-053r1 (data packs and `/reload`).

Before: a world's data packs change functions, loot tables, predicates and
advancements, but no recipes. Cooking, campfires, smithing and brewing each keep
generated facts of their own beside the recipe table. `/recipe` does not exist.

After: the recipes of a world's packs count everywhere a recipe does: they add to
vanilla's, replace those of the same name, and a pack's filter takes some away.
`/reload` swaps them while people play. `/recipe give` and `/recipe take` teach
and unteach.

## Design

**One table for all.** `Menus.Recipes` holds one immutable table. Without a pack
that touches recipes it is the one compiled in; with one, `/reload` and the start of
the server build another from vanilla's data forms and the packs' and publish it.
The grid, crafters, furnaces, campfires, smithing tables, stonecutters, brewing
stands, hoppers, the recipe book, loot that smelts and the packets all read it. The
generated cooking, campfire and smithing facts go, and brewing keeps only its fuels.

**Speed.** Each kind of block finds its recipe by item in a map of the table. A
world without packs pays one lookup of a term that is not there.

**Item tags.** Recipes mostly name tags, and packs mostly bring their own. The item
tags of the packs are read with vanilla's, by vanilla's rules, for the recipes
alone. A client only knows vanilla's tags, so an ingredient whose tag a pack made or
changed goes to it as a list of items.

**A recipe that cannot be used** is left out, with its name and the reason in the
log, and the others stay. Vanilla gives up the whole reload for one.

**`/reload`** sends each player what a join sends: the recipes of the work blocks
and its book. Recipes a player knew stay known, though a pack took them away; they
are dropped at the next join, as in vanilla.

**What a furnace remembers** is recipe names. One that is gone gives no experience.
Cooking times and experience may be anything a pack writes.

## Differences

- A recipe that cannot be used is left out here; vanilla refuses the packs whole.
- Ingredients of a brewing recipe that ask for effects rather than potions are
  refused, with a line in the log.
- The item tags of packs count for recipes only. What else asks for a tag (tools,
  food for animals, enchantments) keeps vanilla's.
- The colour a lamb gets from two dyed sheep stays the one of vanilla's recipes.
- A loot table that smelts gives the item and count of a pack's recipe, without the
  components of its result.
- A block does not remember the last recipe it used. That only shows when two
  recipes take the same input: vanilla goes on with the one it used, and here the
  first in order always wins.
- A player who joins in the very moment of a `/reload` can hold the recipes from
  before it until the next one.

## Acceptance

- Packs of random recipes of every kind, some over vanilla's names, with tags of
  their own and filters, stacked in two layers, give the recipes vanilla has with
  the same packs: the same names, packets, and results of random grids, furnaces,
  campfires, smithing tables, stonecutters and stands. Recipes vanilla's codec
  refuses are refused here too (stage `pack_recipes`).
- Without packs every stage of the work blocks passes as before.
- Over a connection: a pack's recipe is crafted, `/reload` without it takes it
  back and sends the recipes and the book again, `/recipe` gives and takes, and a
  furnace whose recipe is gone can still be emptied (ExUnit).

Client: play in a world with a pack that adds a recipe, change it, `/reload`, and
look at the book, a stonecutter and a furnace. Seen: a pack's recipes in the grid, the
book, a stonecutter and a furnace; gone after `/reload` without the pack and back with
it, without joining again; `/recipe` with its toast.

Reference: 26.3 `RecipeManager`, `ReloadableServerRegistries`, `TagLoader`,
`PlayerList.reloadResources`, `RecipeCommand`, `ServerRecipeBook`,
`AbstractFurnaceBlockEntity`, `BrewingRecipe`, `PotionIngredient`.
