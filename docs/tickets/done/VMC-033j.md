# VMC-033j — Every crafting recipe

Status: Done
Milestone: M6 (`VMC-097`)
Depends on: VMC-033i (the recipe table).

Before: the grid knows the 1,183 ordinary recipes and five special ones written by
hand (books, tipped arrows, maps, shields and banners). Firework rockets and stars,
dyed armor, coloured shulker boxes and bundles, sherds on a pot, two worn tools
into one and the 17 suspicious stews give nothing. A bundle as a result, or held
over one, cannot be clicked.

After: each of vanilla's 1,263 crafting recipes gives vanilla's result, in the
inventory, at a crafting table and in a crafter, and leaves behind what vanilla
leaves.

## The recipe kinds

`RecipeSerializers` has 22. What answers each:

| Kind | Before | Now |
|---|---|---|
| `crafting_shaped`, `crafting_shapeless` | all but the stews | the table |
| `crafting_dye`, `crafting_transmute` | nothing but map copies | the table |
| `crafting_imbue`, `crafting_special_bookcloning`, `crafting_special_mapextending`, `crafting_special_bannerduplicate`, `crafting_special_shielddecoration` | by hand | the table |
| `crafting_decorated_pot`, `crafting_special_firework_rocket`, `crafting_special_firework_star`, `crafting_special_firework_star_fade`, `crafting_special_repairitem` | nothing | the table |
| `smelting`, `blasting`, `smoking`, `campfire_cooking` | `Blocks.CookingRecipes`, `Blocks.Campfire` | unchanged until VMC-008a |
| `smithing_transform`, `smithing_trim` | `Menus.Smithing` | unchanged until VMC-008a |
| `brewing` | `Blocks.Brewing` | unchanged until VMC-008a |
| `stonecutting` | nothing | VMC-034p |

## Design

**One table.** The grid reads the recipes of `Menus.Recipes`, which come from
vanilla's own data form. `Rules` says what a recipe takes, `Assembly` what it makes
and leaves. The generated `recipes.json`, `player_recipes.json` and
`remainders.json` and the hand-written special recipes go.

**Finding one.** Vanilla tries its recipes in the order of their names; the first
that takes the grid wins. The table keeps that order in an index by how many cells
are filled and which item the first of them holds, so a grid meets only a few
recipes. Two of one item may also be a repair, whatever the item, since any item
can carry a durability of its own.

**Clicks.** A bundle takes a whole result, or shows that it cannot; one that is the
result comes out by a left click. A shift click and a throw of all go on while the
grid makes the same item, as in vanilla, not only the same components.

**The dyes' colours** are generated with the recipes.

## Differences

- A shift click on the larger map with no room left makes the new map anyway in
  vanilla and shows it as the result. Here nothing happens.

## Acceptance

- Random grids for each crafting recipe, of stacks with components of their own,
  whole and spoilt, make and leave what vanilla's recipes do, in a grid and in a
  crafter; clicks on the result change the grid, the inventory and the cursor as
  vanilla's menus do (stage `crafting`).
- A special recipe crafted over a connection counts in the statistics and the
  `recipe_crafted` criterion (ExUnit).

Client: craft a rocket with two stars, dye a helmet with two dyes, recolour a full
shulker box and a full bundle, make a pot of four sherds, mend two worn picks,
craft a suspicious stew, take a result with a bundle.

Reference: 26.3 `RecipeSerializers`, `CraftingRecipe`, `ResultSlot`, `BundleItem`,
`AbstractContainerMenu.doClick`, `DyedItemColor.applyDyes`, `FireworkExplosion`.

In the client (M6 run 1, 24 December): rocket, two dyes, full shulker box, pot of four sherds, mended picks, stew, and a result taken by a bundle. PASS.
