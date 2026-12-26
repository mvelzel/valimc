# Compatibility

Target: vanilla Java **26.3 / protocol 777**. ValiMC generates and serves real
vanilla worlds, and a fresh world can be survived from the first night to the
dragon, with enchanting, brewing, trading, raids, riding, taming, maps and
advancements on the way. This page lists
what is **missing**; what works is checked against the vanilla server by the
stages in `scripts/vanilla_stages.py`, and the [checklist](tickets/done/VMC-030.md) knows of each
of vanilla's behaviours whether one does. [VMC-098](tickets/VMC-098.md) holds
the slices behind these rows.

| Area | Missing |
|---|---|
| Protocol | Dialogs of data packs |
| Entities | Small differences: what still differs is named with its reason in [VMC-060a](tickets/VMC-060a.md) |
| Progress | Advancement criteria and statistics of the items above |
| Commands | The slices of VMC-053 in [VMC-098](tickets/VMC-098.md) |
| Data packs | Worldgen, functions, predicates, loot tables, item modifiers, slot sources, number providers, advancements, recipes, tags of every registry, the registries of [VMC-008c1](tickets/VMC-008c1.md), enchantments ([VMC-008c2](tickets/VMC-008c2.md), [VMC-008c4](tickets/VMC-008c4.md), [VMC-008c7](tickets/VMC-008c7.md)), clocks, timelines and dimension types ([VMC-008c3](tickets/VMC-008c3.md)), biomes ([VMC-008c5](tickets/VMC-008c5.md)), dialogs, block transformers and state providers ([VMC-008c6](tickets/VMC-008c6.md)), environment attributes ([VMC-053r8](tickets/done/VMC-053r8.md)), structures placed by hand, and tests ([VMC-053r7](tickets/VMC-053r7.md)) work, with the differences named there, in [VMC-008b3](tickets/VMC-008b3.md), [VMC-008b4](tickets/done/VMC-008b4.md) and [VMC-060a](tickets/VMC-060a.md) |
| Extensions | An extension API; Java plugins and Bedrock are out of scope |

New worlds are flat unless `generator` selects vanilla terrain; a world keeps the
generator it was created with. World and player storage is ValiMC's own log and
checkpoint format (vanilla worlds import and export through Anvil): a crash loses
at most the last frames. See [architecture](architecture.md) and
[configuration](configuration.md).
