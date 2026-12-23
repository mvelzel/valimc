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
| World | Fire spread, lightning, snow and ice forming |
| Blocks and items | Recipe book and autofill, special crafting recipes, written books, maps; fishing, brushes, spyglasses and elytra flight; composters, stonecutters, looms, cartography tables, beacons, conduits, trial spawners and vaults; banners with patterns, heads with a profile, hives with bees and locked containers from a structure or an import, which cannot be broken |
| Entities | Spawn eggs; paintings, item frames, armour stands and displays; minecarts, a player riding anything and the menus of chest boats; taming; horses, bees, foxes, goats, frogs, camels, armadillos, sniffers and breezes; an angry zombified piglin keeping a player from sleeping; the wither and the warden |
| Progress | Advancements, statistics, scoreboards and teams |
| Commands | Functions, command blocks, `/scoreboard`, `/team` and the rest of VMC-053 |
| Extensions | An extension API; Java plugins and Bedrock are out of scope |

New worlds are flat unless `generator` selects vanilla terrain; a world keeps the
generator it was created with. World and player storage is ValiMC's own log and
checkpoint format (vanilla worlds import and export through Anvil): a crash loses
at most the last frames. See [architecture](architecture.md) and
[configuration](configuration.md).
