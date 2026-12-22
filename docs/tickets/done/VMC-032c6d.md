# VMC-032c6d — Campfires

Status: Done
Milestone: M4
Parent: [VMC-032c6](VMC-032c6.md).

A campfire cooks four items at once (`CampfireBlock`,
`CampfireBlockEntity`).

- A use with a `campfire_cooking` input puts it in the first free slot,
  facing-ordered, with its cooking time.
- Lit campfires advance each slot per tick and drop the result above the
  campfire when it is done.
- Unlit campfires count back down.
- Water, a shovel or a splash potion puts it out and drops nothing. Breaking
  it spills the items.
- The smoke particles and the crackle are client-side; the server sends
  the entity's item update.

The four slots and their progress are an owned entry and tick with the
section.

Acceptance: the oracle's cooking traces for every recipe, put out and lit
again; items through a restart. Client scenario (M4 batch): cook four
items on a campfire and put it out mid-cook.

## Result (December 11, 2026)

`Valimc.Blocks.Campfire` holds a campfire's four slots, each slot's
progress and its total. `place_food` puts an input in the first empty slot
with its recipe's time; `cook_tick` advances the slots of a lit campfire and
drops a finished slot's result, or the item itself without a recipe, and
keeps its progress; `cooldown_tick` counts an unlit campfire's slots down
by two, clamped to the total, as `CampfireBlockEntity` does. The recipes and
inputs come from `priv/crafting/campfire.json`, generated from vanilla's
recipe manager. `update_tag` is vanilla's `getUpdateTag` (`Items` only).

Campfires and soul campfires are owned containers now (`block_entity`
`:campfire`; snapshot tag 10: the eight counters, then the slots). They
tick with the region's cooking batch while lit or cooling; a progress-only
change keeps the revision and is checkpointed lazily, a slot change bumps
it. Drops are item entities at the block corner (`Containers.dropContents`
order), in the same commit as the slot change. Every change publishes the
block entity's update packet, and chunk packets carry it.

Use: an input with a free slot is placed (one consumed outside creative,
the hand swings); a full campfire consumes the click. A `#douses_campfires`
item (shovels) puts a lit campfire out with level event 1009 and wears the
tool. A water bucket waterlogs it unlit with the extinguish sound. A splash
or lingering potion that `#douses_fire` puts out fire and lit campfires at
the face it hit, the block it hit and the four beside the face, with
event 1009. Flint and steel and fire charges light a campfire that can be
lit, with their sounds; a small fireball lights one it hits. Breaking a
campfire spills its items. Anvil import owns a stored campfire (items,
`CookingTimes`, `CookingTotalTimes`, short arrays as `System.arraycopy`)
and export writes them back; generated campfires with items stay kept.

Oracles: `CampfireOracle facts` writes every `campfire_cooking` recipe and
input (9 recipes, 600 ticks each), checked by the `campfire_facts` stage;
`CampfireOracle tick` runs 12 scripts (placement into each slot, a full
campfire, every recipe, putting out and relighting mid-cook, an input
without a recipe) through a real `CampfireBlockEntity` and records slots,
counters, drops and the update tag at 82 steps. `check_campfire_tick.exs`
replays them through `Campfire` and matches every step, including the
update tag's bytes. `AnvilContentOracle` now records a campfire's items and
counters, and its campfire fixture (mid-cook, two slots) is owned and
compared.

The ticket's first item names slots "facing-ordered"; vanilla fills the
first empty slot by index, and the client draws each index rotated by the
facing, which is what ValiMC does.

Tests: `campfire_region_test.exs` (cooking through the region's batch:
potato and beef finish at their times and drop at the corner; an unlit
soul campfire cools by two and survives a restart; a live owner places
four foods, refuses a fifth, serves the update packet, puts out with a
shovel and spills four items when mined), a campfire in
`anvil_block_entity_test.exs` and the small fireball in
`projectile_test.exs`.

Checks: the affected suites (campfire, Anvil block entities, export and
chunks, containers and their lifecycle, spills, cooking and brewing,
hoppers' and named containers' regions, menus, placement, buckets,
projectiles and potions, portals and fire; 115 tests) pass, and
`check_vanilla.py --changed origin/main --skip-tcp --regen` passes its 28
stages (among them `campfire_tick`, `campfire_facts`, `anvil_content`,
`placement`, `hoppers`, `block_loot` and the live worldgen stages).

Deviations and gaps: candles are not lit or put out with campfires, by
potions or by fire; flaming arrows do not light campfires (only small
fireballs do); dispensers do not light campfires with flint and steel or
put them out with a water bucket's sound; a held campfire's
`minecraft:container` component is not applied on placement; the
campfire's game events (`BLOCK_CHANGE`) are not modelled. Smoke, the
crackle and the signal fire's column are client-side.

Client scenarios (M4 batch): place four raw foods on a lit campfire and
collect the cooked items it drops; put it out with a shovel mid-cook, see
the food stay and stop cooking, light it again with flint and steel and
let it finish; throw a splash water bottle at a lit campfire; break one
with food on it and collect the items; rejoin and see the food still on
the campfire.

Seen on the client in M4's runs; [VMC-084](VMC-084.md#client-runs-item-1) says what was not.
