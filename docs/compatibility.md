# Compatibility

Target: vanilla Java **26.3 / protocol 777**. ValiMC generates and serves real
vanilla worlds, and a fresh world can be survived from the first night to the
dragon, with enchanting, brewing, trading, raids, riding, taming, maps and
advancements on the way. This page lists
what is **missing**; what works is checked against the vanilla server by the
stages in `scripts/vanilla_stages.py`, and the [checklist](tickets/done/VMC-030.md) knows of each
of vanilla's behaviours whether one does. The [backlog](backlog.md) holds the
tickets-to-be behind these rows.

| Area | Missing |
|---|---|
| Protocol | Signed chat and command signatures, resource packs, dialogs, spectator camera |
| Player | The locator bar; the camera's tilt when hit |
| Blocks and items | Placing recipes from the recipe book and its settings, special crafting recipes; fishing and brushes; stonecutters, cushions, respawn anchors, lodestone compasses, trial spawners and vaults |
| Entities | An angry zombified piglin keeping a player from sleeping; the small differences of [VMC-097](tickets/VMC-097.md)'s slices |
| Progress | Advancement criteria and statistics of the items above |
| Commands | The ones listed under VMC-053 in the [backlog](backlog.md) |
| Data packs | Worldgen, functions, predicates, loot tables and advancements work; recipes, item modifiers, other tags and registries do not |
| Extensions | An extension API; Java plugins and Bedrock are out of scope |

New worlds are flat unless `generator` selects vanilla terrain; a world keeps the
generator it was created with. World and player storage is ValiMC's own log and
checkpoint format (vanilla worlds import and export through Anvil): a crash loses
at most the last frames. See [architecture](architecture.md) and
[configuration](configuration.md).
