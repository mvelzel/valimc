# VMC-053r4b — Every loot condition, number and predicate part of packs

Status: Awaiting client
Milestone: M7
Depends on: VMC-053r4a.

A pack's predicate or table that asks for something ValiMC does not know is refused
whole. After, every loot condition, number provider, entry, NBT and score provider and
slot source of vanilla's registries is read and answered, in commands and in play.

Acceptance:

- Each entry of vanilla's registries `loot_condition_type`, `context_int_provider_type`,
  `context_float_provider_type`, `loot_pool_entry_type`, `loot_nbt_provider_type`,
  `loot_score_provider_type`, `slot_source_type` and `data_component_predicate_type` is
  answered as vanilla answers it, or named below with its reason.
- A pack's table with such parts drops in play (a broken block, a killed mob, a chest).

Reference: 26.3 `LootItemConditions`, `ContextIntProviders`, `ContextFloatProviders`,
`EntityPredicate`, `LocationPredicate`, `ItemPredicate`, `DataComponentPredicates`.

## Decisions

- **One reading for all.** `/execute if predicate`, a selector's `predicate`, conditions of
  tables and modifiers and the item filters of slot sources use the same conditions
  (`Valimc.Commands.LootData.Conditions`, `.Entities`, `.Places`, `.Items`, `.Numbers`);
  `Valimc.Commands.Predicates` is what is left of the reader of VMC-053r3.
- **A command asks owners, play does not.** In play a table is drawn in the process that
  owns the place, which would wait for itself. It knows what its caller says: the victim's
  type, uuid, fire and age, its own properties, its vehicle's type, the attackers with
  their weapon, the tool, the block, and what is published, such as scores and storage.

## Not answered

| | |
| --- | --- |
| `environment_attribute_check`, `environment_attribute` | ValiMC has no environment attributes: refused with that reason, VMC-053r8 in [VMC-098](VMC-098.md) |
| `type_specific/lightning` | a bolt is not kept after it struck: refused |
| `structures` of a place | only those a region keeps: with spawns of their own, bastions, end cities and strongholds; another is refused by name |

## Other than vanilla

- In play, what the owner does not know does not match: a player's statistics, recipes,
  advancements and what they look at, light, structures and raids of a place, the data
  of a block entity, and an entity's NBT, equipment and effects.
- `periodic_tick` counts from the game time and the entity's id, not from its age.
- Only players sneak, sprint and swim here.
- `is_in_water` looks at where the entity is now, vanilla at its last tick.
- A `time_check` with a period of zero is refused when it is read. Vanilla fails when it
  is asked.

Found on the way and put right: an `entity_properties` without a predicate now holds
where there is no such entity, in Rust too; a mob's death tells a table its type.

## Checks

Stage `command_scripts` has `loot_context.txt`: every component predicate, part of an
entity and of a place, the other conditions, and tables that ask a tool, a block or
a killed entity. The names were taken from vanilla's registries, and each is in a script
but those under "Not answered". `test/loot_data_test.exs` has a condition in play,
`test/pack_advancements_test.exs` what only a player answers.

## Client scenarios

1. A pack's `minecraft:entities/pig` with a condition `entity_properties` of `this` as
   `pig` and a count from a score: a killed pig drops as many as the score says.
2. `/execute if predicate {type:"entity_properties",entity:"this",predicate:{"type_specific/player":{input:{sneak:true}}}}`
   run by a function each tick with a `say`: it speaks only while the player sneaks.
