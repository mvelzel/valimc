# VMC-052c — Advancements

Status: In progress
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
