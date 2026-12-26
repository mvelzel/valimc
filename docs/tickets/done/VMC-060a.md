# VMC-060a — Every named difference, once more

Status: Done
Milestone: M7
Depends on: the slices of [VMC-098](../VMC-098.md) before it.

Tickets name what stayed different from vanilla when they were closed. Later slices closed much
of it without saying so there. This ticket goes through all of those lists and the checklist
again, against today's code: what a player or operator can notice and is of a sensible size is
closed, and what stays is named here once, with its reason.

The checklist itself has nothing missing: its last entries, `/test`, test blocks and
`resource_selector`, are closed by [VMC-053r7](VMC-053r7.md).

## Closed

| # | Difference | Now |
|---|---|---|
| 1 | A jigsaw block's GENERATE updated neighbours | Pieces are placed as vanilla's are: the blocks do what they do when placed, those around hear nothing |
| 2 | A fishing hook passed through fireballs, wind charges and shulker bullets | It sticks to them; a fireball or wind charge flies off along the angler's look. A player's thrown snowball turns them that way too, which it did not |
| 3 | A chest turned by command, or joined by a second one, closed for who had it open | It is the same container: its view stays and shows its own slots |
| 5 | `/tp` stopped a player on axes given with `~`, and `facing` was sent as angles | The client is told what is relative and keeps its motion there; `facing` goes as the place looked at. Other entities keep their motion on such axes too |
| 6 | A list of `/posteffect` was lost when a player left | It is in the player's file and is shown again |
| 7 | A projectile's `Owner` far away was unknown | Any entity of the group's sections and any player online are found |
| 8 | A mooshroom's rider fell off when it was sheared | They ride the cow |
| 9 | A fuel, brewing fuel or compostable a command gave a stack was refused or not read | Furnaces, brewing stands, composters and hoppers read numbers and vanilla's names |
| 10 | What an item does as it saves from death: its teleport and its sound | Both work for players |
| 11 | Locks did not test potions, containers, bundles, fireworks, books, attributes, trims, songs and villager variants | Locks ask the same item predicate loot and commands use (`Protocol.ItemPredicate`) |
| 12 | Loot that smelts lost the components of a pack's result | It has them |
| 13 | A pack's brewing recipe that asks for effects was refused | It works |
| 14 | A lamb's colour ignored a pack's dyes | It follows the recipes in force |
| 15 | A pack's `rod` and `entity` conditions of `fishing_rod_hooked` | Both are tested |
| 16 | The Ender Dragon in water was no conduit's target | It is, and is not hurt, as in vanilla |
| 17 | A falling block that a geyser holds kept its fall | It has fallen one block at most |
| 19 | A warden struck by a mob while still red from the last blow did not mind | It does |
| 20 | A spectator lost the eyes of who changes dimension and stayed behind | They go along and have their own eyes there |
| 21 | `FallHurtAmount` and `FallHurtMax` of a falling block were not kept | They are, and decide the damage |
| 22 | Food and drink with consume effects of their own were not eaten; a drink whose bottle found no room was refused | Every consume effect works on any item; the bottle falls before the player |

Two more turned out to be closed already: a dying snow golem leaves snow, and a dying copper
golem weathers (18).

## Stays

| Difference | Why |
|---|---|
| A plain chest beside a copper one that a pack puts in one tag, and a chorus plant on air (4) | Only a pack that puts the wrong blocks in vanilla's tags shows either |
| An open double chest that a command turns or parts closes | Vanilla goes on showing slots of blocks that are no longer one chest |
| A mob in a section of another group that shot or threw something is not known as its owner | Asking another group's owner from a tick would block it |
| A mob saved from death by an item with a teleport or sound of its own gets only its effects | Only a command makes such an item |
| A fuel's number by a pack's own provider counts as none | Its conditions need the loot evaluator inside every furnace's tick |
| A drink of Instant Health 30 and up is refused | Vanilla's own number overflows there |
| Groups of sections tick beside each other: orders, draws and acts across a border may come a tick late | It is what makes ValiMC scale; no player can tell |
| A function or command block runs beside its group's tick, with bounds on time and queue | The same; the bounds keep a pack from stopping the server |
| Randoms are a group's, not the level's | The same chances; nobody can see the seed |
| `/ride` seats only what lives on what lives, and boats in minecarts | Any entity on any other needs passengers in every kind of body: about 800 lines, for a scene only commands make |
| Experimental features (`minecart_improvements`, `redstone_experiments`, `trade_rebalance`) | Off in vanilla; each is a system of its own, well over 500 lines |
| Dimensions of packs, and dimension types outside -64 to 320 | The heights are part of the storage format: thousands of lines |
| Requirements of a pack's enchantment on another entity's NBT or inventory, on a structure, the light or a block entity's data hold for nobody; a mob that strikes does not know its victim when it asks | The entity's owner does not have them ([VMC-008c7](VMC-008c7.md)); time, rain, places, scores and teams are asked |
| In play, predicates of packs know of NBT, equipment and the place only what the owner holds | Asking other owners from a tick would block it |
| One bad file of a pack keeps only itself out, not the whole pack | Kinder to a server's owner, and logged |
| Messages for data that is not right are in ValiMC's words, at vanilla's place | They are texts of a library vanilla uses |
| A pack that puts a sign, creaking heart or speleothem tag on blocks without its property | Vanilla crashes on it |
| Structure files from before 1.21.5 are refused | Their items and texts need fixers of years of versions |
| Structure blocks load no chunks | A block must not start generation from a tick |
| Offline servers look up no profiles | They would ask Mojang for names nobody proved |
| A seventh banner layer from a modified client is refused | Vanilla only checks it in the client |
| A loot table is stopped after a million steps | Bounds on what a pack may cost |
| Codec leniencies nobody can store (a stack no slot can hold; yaw of a frame; float text past its range) | Vanilla loses or never reads them |
| Several items that fit one ingredient: the first is taken | Vanilla's choice changes with each start |

## Checks

`scripts/command_scripts/last_differences.txt` runs jigsaw pieces, fuels, composters, brewing
and smelting by a pack, teleports and falling blocks on vanilla's server and on ours.
`test/named_differences_test.exs` has locks, dyes, loot and the advancement; fishing, riding,
spectating, geysers, double chests and the player's file are in the tests of those features, as
are the Ender Dragon at a conduit (`springs_region_test.exs`), a far owner
(`group_projectile_test.exs`) and the struck warden (`warden_region_test.exs`).

## For the client

In creative, with commands allowed, unless said otherwise:

1. Fly sideways and run `/execute at @s run tp @s ~ ~5 ~` while moving: the flight goes on without a
   jolt. `/tp @s ~ ~ ~ facing 0 64 0` turns the view to that place.
2. `/posteffect add @s minecraft:invert`, leave and come back: the colours are still inverted.
3. In survival, `/give @s bread[consumable={on_consume_effects:[{type:"teleport_randomly"}]}]` and eat
   it: it is eaten and the player lands elsewhere.
4. `/summon fireball ~ ~1 ~5` in front of the player and cast a fishing rod at it: the fireball
   flies away along the look, with the hook on it.
5. With two players: one opens a single chest, the other places a second one beside it. The first
   still sees 27 slots, and what they move stays.
6. With two players: a spectator clicks the other, who then walks through a Nether portal. The
   spectator arrives in the Nether too, with their own eyes.

Client runs of M7 (2026-12-26), all passed: a chest that grows while open keeps what is moved, a
spectator follows through a portal, and mobs of two players far apart move evenly.
