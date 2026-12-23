# VMC-052c — Advancements

Status: Awaiting client
Milestone: M5 content (`VMC-096`)
Depends on: VMC-052a (statistics, whose way of gathering this follows), VMC-053
(commands), VMC-042b (the structures a chunk keeps).

Before: no advancements. The screen (L) is empty, nothing gives a toast or a
chat line, `/advancement` does not exist, and the recipe book learns only
cooking recipes.

After: every vanilla advancement, its criteria and rewards, the screen, toasts,
announcements, `/advancement`, the recipes that recipe advancements unlock, and
progress kept with the player and in vanilla's files.

## Design

**Facts.** `AdvancementsOracle` writes `priv/advancements/advancements.json`
from vanilla's own registries: each advancement's criteria as data, its
requirements, rewards, network form and place on the screen, and its name in
chat. Nothing is written by hand. `Advancements.Facts` indexes the criteria by
trigger when it compiles, and `Advancements.Predicate` compiles the conditions.
It raises on a condition it does not know, so a new version cannot lose one in
silence.

**Events.** `Player.Advancements.trigger/3` is called where a thing happens, as
`Statistics.award/3` is. It drops an event no criterion listens for and
gathers the others in the group's own memory, with the plain facts of that
moment (the block as it is after, the tool as it was before). The player takes
them in its own tick; those for a player of another group go there with the
group's end-of-tick message. No process is asked and an event costs no message.

**Listeners.** A criterion listens while its advancement is not done and it is
not obtained. That is read from the progress, not kept beside it.

**What is checked without an event.** Inventory: only when the slots are not
the ones checked last, and then only the slots that differ, through an index
from item to criteria. Location: every 20 ticks, vanilla's own interval; the
biome's criteria are found through an index from biome to criteria, and a
structure is asked for only while its criterion listens. Levitation, falls and
item use run only during them.

**Structures.** A chunk kept the starts of structures that override spawns. It
now also keeps the three others the criteria ask for (bastion remnant, end city,
stronghold). Chunks generated before this lack them.

**Progress.** The session's `:advancements`, `%{group => %{id => %{criterion =>
seconds}}}`, durable with the player, one record a group, so an award writes a
small record. The recipes a player knows move to a record of their own.

**Place on the screen.** Vanilla's layout walks children in the order of an
identity hash, so it differs between two starts of the same server. The oracle
gives the children in the order of their ids; the layout itself is vanilla's.

**Out of scope.** Data packs do not load, so an advancement's loot and function
rewards, which no vanilla advancement has, are not built; nor are the triggers
no vanilla advancement uses (`used_ender_eye`, `voluntary_exile`,
`default_block_use`, `any_block_use`). Placing a recipe from the recipe book,
its settings and `limited_crafting` belong to the recipe book.

## Acceptance

- Every advancement and criterion of vanilla's data is there, with its rewards,
  network form and announcement (stage `advancements`).
- Random grants and revokes give vanilla's packets, visibility, announcements
  and file; files are read as vanilla reads them; every path of `/advancement`
  gives vanilla's feedback and result (stage `advancements`).
- Each trigger's conditions pass and fail as vanilla's do (stage
  `advancements`).
- Every event ValiMC has reaches its trigger (ExUnit); the others are listed
  below with the slice that must call them.
- Progress survives a rejoin, a restart and a change of group; older player
  files load (ExUnit).
- An idle player costs nothing measurable; the inventory and location checks
  are measured below.

## Result (December 23, 2026)

1,866 advancements with 4,045 criteria of 54 triggers. An event reaches 39 of the
triggers; `impossible` never happens, and `fall_after_explosion` and 13 others wait for
what is listed below, as do some criteria of the triggers that are reached.
The recipe book learns the recipes that recipe advancements give and those a player
crafts.

Oracles: stage `advancements` (grants, revokes and commands of two players against
vanilla's packets, messages, rewards and files; vanilla's reading of files; made
events against every trigger's conditions) and stage `recipe_book`, which replaces
`cooking_recipe_book`.

Tests: `advancements_test.exs`, `advancements_connection_test.exs` (items, blocks,
crafting, eating, wolves, lightning, a rejoin, the command and the selector),
`player_handoff_connection_test.exs` (an event in another group),
`player_storage_test.exs` (older files, one record a group, the export).

What it costs, one player with 36 kinds of items, on a computer busy with other
work (a test build, medians):

| Work | Time |
|---|---|
| A tick in which nothing changed | 1.8 µs |
| The location checks, every 20 ticks | 32 µs |
| A step into other blocks | 13 µs |
| One slot changed | 19 µs |
| The first look at a full inventory, once a login | 1 to 3 ms |
| `/advancement grant @s everything` | 17 to 45 ms |

An idle player so costs about 3.4 µs a tick, 0.007 % of its 50 ms.

## Triggers that wait

A slice that brings the event calls `Valimc.Player.Advancements.trigger/3`, or the
function of `Player.Advancements.Events` named here. `Predicate`'s documentation says
what a subject holds.

| Trigger | Event | Ticket |
|---|---|---|
| `started_riding` (`player` with a `vehicle` and its `passengers`) | A boat with a goat | VMC-046a2 |
| `item_durability_changed`, `ride_entity_in_lava` (with `vehicle`) | Striders | VMC-046d |
| `tame_animal` | Cats, parrots by `Events.interacted/5` as wolves; horses by riding | VMC-043h, VMC-046c |
| `player_interacted_with_entity` | A frog on a lead (its shown `frog_variant` is enough), a snifflet fed, an armadillo brushed | VMC-043k, VMC-043l |
| `bee_nest_destroyed`, `slide_down_block`; `Events.used_on_block/4` of a hive with `smokey` | Bees and honey | VMC-043j |
| `allay_drop_item_on_block`, `thrown_item_picked_up_by_player` | Allays | VMC-043l |
| `player_interacted_with_entity`, `fall_after_explosion` (`Checks.exploded/3`) | Sulfur cubes, wind charges | VMC-043m |
| `summoned_entity`, `construct_beacon` | An iron golem or wither built, the dragon called back, beacons | VMC-045b |
| `avoid_vibration`, `kill_mob_near_sculk_catalyst` | Sculk | VMC-045c, VMC-051e |
| `fishing_rod_hooked` (`item` is a list: the catch and a hooked item) | Fishing | VMC-034 |
| `using_item` (with `looking_at`, the entity seen) | Spyglasses | VMC-034 |
| `Events.used_on_block/3` | Vaults, a compass on a lodestone | VMC-034 |
| `recipe_crafted` (`Events.crafted/3`) | A decorated pot of sherds | VMC-033 |

## Not as in vanilla

- The tree's layout is one of those vanilla's may be: it differs there from start to start.
- An event counts in the player's next tick, so what a criterion asks of the player
  itself (its place, what it wears) is read then.
- Obtained times are whole seconds and written in UTC.
- What is worn or held in the off hand counts at once, also while a container is open.
- A block stood on is the one just below the feet.
- Lightning struck near a player counts for the players of the group around it, not
  for all within 256 blocks. The one criterion asks for thirty.
- A player killed by an arrow is not one of Arbalistic's five kinds.
- Every dropped item has a thrower, also what `/give` could not place.
- Files of older versions are not converted; ids that are gone fall out.
- Interactions with merchants and name tags, fire lit by a player and what spectators
  do give no event. No vanilla criterion asks for them.

## Client scenarios

With the milestone's handoff, a new survival player:

1. Open the screen (L): empty. Take a crafting table: a toast for its recipes, and the
   Minecraft tab is there. Mine stone: the "Stone Age" toast and its chat line, whose
   name shows the description when pointed at.
2. The tree draws its icons, lines and frames; a tab chosen is still chosen after the
   screen closes and opens. Hidden advancements do not show.
3. Take planks: the recipe book toast, and the new recipes in the book.
4. `/advancement grant @s only adventure/kill_a_mob zombie`, then from the root: the
   progress bar counts; a challenge plays its sound and gives its experience.
5. `/gamerule show_advancement_messages false`: a toast, no chat line.
6. `/advancement revoke @s everything`, then `grant @s everything`: the screen empties
   and fills, and the client keeps running.
7. Rejoin: the same progress, no toasts again.
8. Tame a wolf, enter the Nether, sleep in a bed: their advancements.

Reference: 26.3 `advancements.*` (`AdvancementTree`, `TreeNodePosition`,
`predicates.*`, `triggers.*`),
`server.PlayerAdvancements`, `server.advancements.AdvancementVisibilityEvaluator`, `server.ServerAdvancementManager`,
`server.commands.AdvancementCommands`, `stats.{RecipeBook,ServerRecipeBook}`,
`network.protocol.game.{ClientboundUpdateAdvancements,ClientboundSelectAdvancementsTab,
ServerboundSeenAdvancements,ClientboundRecipeBookAdd}Packet`,
`world.entity.{LightningBolt,TamableAnimal,Mob}`.
