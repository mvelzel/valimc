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
| Protocol | Signed chat and command signatures, resource packs, dialogs |
| Entities | A boat that a minecart takes aboard; small differences, each named in its slice of [VMC-097](tickets/done/VMC-097.md) |
| Progress | Advancement criteria and statistics of the items above |
| Commands | The slices of VMC-053 in [VMC-098](tickets/VMC-098.md) |
| Data packs | Worldgen, functions, predicates, loot tables, advancements, recipes and tags of every registry work, but for what holds, places and connects blocks and the rules that name what vanilla's tag holds ([VMC-008b3](tickets/VMC-008b3.md), [VMC-008b4](tickets/VMC-008b4.md)); item modifiers and other registries do not |
| Extensions | An extension API; Java plugins and Bedrock are out of scope |

New worlds are flat unless `generator` selects vanilla terrain; a world keeps the
generator it was created with. World and player storage is ValiMC's own log and
checkpoint format (vanilla worlds import and export through Anvil): a crash loses
at most the last frames. See [architecture](architecture.md) and
[configuration](configuration.md).
