# VMC-033i — The recipe book

Status: Done
Milestone: M6 (`VMC-097`)
Depends on: VMC-033a (grids), VMC-034 (furnaces), VMC-052c (known recipes).

Before: the client's recipe book lists what the player knows, but a click on a
recipe does nothing. The server forgets whether the book is open, whether it
shows only what can be made, and which recipes are new. The game rule
`limited_crafting` reaches the client and changes nothing on the server.

After: a click on a recipe moves its ingredients into the grid, a click with
shift as many as fit, and one the player lacks items for shows as a ghost. That
works in the inventory, the crafting table, the furnace, the smoker and the blast
furnace, which are vanilla's `RecipeBookMenu`s. The book's settings and new
recipes are kept with the player. With `limited_crafting` an unknown recipe gives
no result.

## Design

**One fact source.** `RecipesOracle` writes `priv/crafting/vanilla_recipes.json`:
all 2,042 recipes as vanilla's own data form, tags kept as tags, in the order
vanilla registers them. `Menus.Recipes.Parser` reads that form and
`Menus.Recipes.Table` builds what the server needs from it: the recipes by name,
their numbers in the book, their displays and network entries. The generated
`recipe_book.json` goes. Data packs (VMC-008a) go through the same parser, so
vanilla's recipes test it. The crafting menus move to the table in VMC-033j.

**Placing.** `Menus.RecipePlacement` plans a whole placement on the inventory and
the grid as one step: what the grid held goes back, the ingredients come from the
hotbar first and then the storage, and the result is one new inventory. A grid of
the player's own changes in its session. A furnace's changes at its owner through
the same call as a click (`Region.container_click/6`), so a crash keeps both sides
or neither. Creative players drop what no longer fits; others are refused, as in
vanilla.

**Which item an ingredient takes.** Vanilla searches an assignment of items to
ingredients in the order of an identity hash, so among several planks its choice
differs between two starts of the same server. ValiMC runs the same search in the
order the items lie in the inventory. The oracle gives its own order with each
case, and the check runs ours in that order, so everything else compares exactly.

**The book's state.** `:recipe_book`, durable with the player: which recipes are
new and the settings of the four books. Player files of vanilla worlds carry both
(`recipeBook`).

**Limited crafting.** The inventory holds the known recipes while the rule is on,
so every place that derives a result withholds it. It is not saved.

## Acceptance

- The packets of every recipe, learned and known, and the ghost of each display
  equal vanilla's (stage `recipe_book`).
- Random inventories, grids, recipes, both kinds of click, survival and creative,
  in all five menus leave the same slots, drops and ghosts as vanilla's menus
  (stage `recipe_placement`).
- Settings, seen recipes, a placement and a ghost over a connection; they survive
  a restart and an import and export (ExUnit).

## Differences from vanilla

- Among several items that fit one ingredient ValiMC takes the first in the
  inventory; vanilla's choice changes from one start of the server to the next.

## Results

Vanilla and ValiMC leave the same slots, drops and ghosts after 15,024 clicks in
6,000 random menus. The packets of all 1,739 recipes a player can know, all 1,746
ghosts and all 256 settings are equal. Over a connection the settings, new recipes,
a placement in the own menu, a crafting table and a furnace, a ghost and
`limited_crafting` work; the book outlives a rejoin and an import and export.

Client: open the book in the inventory, a crafting table and a furnace; click a
recipe, click it again, shift-click it, click one without its items; new recipes
bounce once; rejoin with the book open.

Reference: 26.3 `ServerPlaceRecipe`, `PlaceRecipeHelper`, `StackedContents`,
`AbstractCraftingMenu`, `AbstractFurnaceMenu`, `ServerRecipeBook`,
`RecipeBookSettings`, `ServerGamePacketListenerImpl.handlePlaceRecipe`,
`RecipeManager.unpackRecipeInfo`, `ResultContainer.setRecipeUsed`.

In the client (M6 run 1, 24 December): the book in the inventory, a table and a furnace, the placed and shift-clicked recipe, the red ghost and the book still open after a rejoin. PASS; whether new recipes bounce once was not caught in a picture.
