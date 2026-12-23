# Compatibility

Target: vanilla Java **26.3 / protocol 777**. ValiMC generates and serves real
vanilla worlds, and a fresh world can be survived from the first night to the
dragon, with enchanting, brewing, trading and raids on the way. This page lists
what is **missing**; what works is checked against the vanilla server by the
stages in `scripts/vanilla_stages.py`. The [backlog](backlog.md) holds the
tickets-to-be behind these rows.

| Area | Missing |
|---|---|
| Protocol | Signed chat and command signatures, data-pack reload, resource packs, dialogs, spectator camera |
<<<<<<< HEAD
| Blocks and items | Placing recipes from the recipe book and its settings, special crafting recipes; fishing and brushes; composters, stonecutters, trial spawners and vaults; hives with bees, which cannot be broken |
| Entities | A player riding a mob; horses, bees, camels and breezes; an angry zombified piglin keeping a player from sleeping; the wither |
=======
| Blocks and items | Placing recipes from the recipe book and its settings, special crafting recipes; fishing and brushes; composters, stonecutters, looms, conduits, trial spawners and vaults; banners with patterns, heads with a profile, hives with bees and locked containers from a structure or an import, which cannot be broken |
| Entities | A player riding a mob; horses, bees and camels; an angry zombified piglin keeping a player from sleeping; the wither |
>>>>>>> 9704aa9e
| Progress | Advancement criteria and statistics of the entities and items above |
| Commands | Functions, command blocks and the rest of VMC-053 |
| Extensions | An extension API; Java plugins and Bedrock are out of scope |

New worlds are flat unless `generator` selects vanilla terrain; a world keeps the
generator it was created with. World and player storage is ValiMC's own log and
checkpoint format (vanilla worlds import and export through Anvil): a crash loses
at most the last frames. See [architecture](architecture.md) and
[configuration](configuration.md).
