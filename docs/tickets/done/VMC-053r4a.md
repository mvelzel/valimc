# VMC-053r4a — Tables and modifiers written as data, and `/item modify`

Status: Done
Milestone: M7
Depends on: VMC-053q5 (`/loot`, `/item`), VMC-053r3 (predicates and tables of packs).

`/loot` takes a table by its name only, `/item` knows no modifiers, and a pack's
table may use only the parts vanilla's own tables use. After, a table, a modifier
and a slot source are taken by name and written in place, packs bring
`item_modifier` and `slot_source`, and all 41 loot functions run.

Acceptance:

- `/loot … loot|fish <table>`, `/item modify`, `/item … from … <modifier>` and every
  slot argument take a name or SNBT, with vanilla's errors and suggestions.
- Every loot function gives vanilla's stack and leaves the random where vanilla leaves it.
- A pack's modifiers, slot sources and number providers load with its other files and
  change with `/reload`.
- The three `equipment/trial_chamber` tables run in `/loot`.

Reference: 26.3 `ItemCommands`, `LootCommand`, `ResourceOrIdArgument`,
`SlotSourceArgument`, `LootItemFunctions`, `SlotSources`, `LootTable`, `LootPool`.

## Decisions

- **A second evaluator, in Elixir** (`Valimc.Commands.LootData`). Vanilla's tables and the
  pack tables made of the same parts stay in Rust. What Rust does not know, and every
  table that refers to it, runs in Elixir, as does all that is written in a command. The
  other way, functions in Rust that ask Elixir and are run again, would carry every
  component through Rust's own stack. The missing functions are about components, text,
  scores, storage and the world, which Elixir holds; and no world without packs runs them.
- **Both draw alike.** Rust is held to vanilla by the stage `loot`, a test holds Elixir
  to Rust over all of vanilla's tables, the random's state included, and the command
  scripts hold Elixir to vanilla for what Rust does not know.
- **References stay names** and are looked up when they are used, so that a pack cannot
  grow a table by naming one twice at each level. What names something missing, or
  itself, is left out when the packs are read, with a warning.
- **Slots of a command** are read from their owner, worked on in the command, and put
  back only where the owner still has what was read; else the command reads again.

## Where it is

| | |
| --- | --- |
| `Valimc.Commands.LootData` | what packs hold and what is written in a command: read, linked, evaluated |
| `… .Tables`, `.Modifiers`, `.SlotSources`, `.Items` | tables, the 41 functions, slot sources, item predicates |
| `… .Draws` | the random of one evaluation and its budget of a million steps |
| `… .Play` | a table that `Valimc.Blocks.Loot` hands over in play |
| `Valimc.Commands.SlotWork` | a command's work on slots others may change meanwhile |

A world without such packs pays one lookup of a term that is not there for each table.

## Other than vanilla

- What a codec says of data that is not right (`failed_to_parse`) is in ValiMC's words,
  under vanilla's message and at vanilla's place.
- One bad modifier, table or slot source keeps itself and what refers to it out;
  vanilla then loads no pack at all.
- A stack no slot can hold, such as a pile of things that wear out, is refused with
  its reason. Vanilla hands it out and loses it when it saves.
- A table that takes more than a million steps is stopped and gives nothing.

Found on the way and put right: `loot … items` failed for a table that made an empty
stack, a potion's own effects written with plain numbers were refused, and a written
book was named by its kind and not by its title.

## Checks

Stage `command_scripts` has `loot_data.txt` and `item_modify.txt` with the pack
`loot_data`: every function, entry, number and slot source, by name and in place, their
errors, and `/item` on blocks, entities and what items hold. All 3,738 commands of the
stage give vanilla's results and messages. `test/loot_data_test.exs` has the two
evaluators side by side, a pack's table in play, a reload, and what is stopped or refused.

## Client scenarios

1. `/item modify entity @s weapon.mainhand {type:"set_name",name:{text:"Blade",color:"gold"}}`
   with a sword in hand: the name changes in the hotbar at once. While it is typed, the
   chat suggests the names of a pack's modifiers.
2. `/loot give @s loot {pools:[{rolls:3,entries:[{type:"item",name:"diamond"}]}]}` gives
   three diamonds; `/loot give @s loot minecraft:equipment/trial_chamber` gives armour or
   nothing.
3. A pack whose `minecraft:blocks/stone` has a `set_lore` function: broken stone gives an
   item with that lore, and another line after the file is changed and `/reload` is run.

Client runs of M7 (2026-12-26), all passed: broken stone has the lore of a pack's table, and the
new line after `/reload`.
