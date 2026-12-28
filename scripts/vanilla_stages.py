"""Vanilla oracle stages for `check_vanilla.py`.

Each stage runs in its own scratch directory; stages are independent and run in
parallel. Steps run in order inside a stage. `@name` is a file in the stage's
scratch directory. Step kinds:

- ("java", Class, *args): run a compiled `scripts/*.java` oracle on the pinned jar
  (restored from the oracle cache when its key is known, unless it reads ValiMC output)
- ("regen", Class, *args): fact extraction whose outputs only feed `same` steps; runs
  with `--regen`, otherwise only from the cache (else reported as not verified)
- ("check", "check_x.exs", *args): `mix run --no-start scripts/check_x.exs`
- ("app", "check_x.exs", *args): `mix run` with a started app on port 0 and a fresh world
- ("same", "@generated.json", "priv/..."): generated JSON must equal the committed facts

Register every new oracle/checker here (or in HELPERS); `check_vanilla.py --audit`
fails on unregistered scripts.
"""

# Sources that are compiled with the oracles but are not stages of their own.
HELPERS = {
    "Pin": "the version every oracle is written for, checked against priv/version.json",
    "VerifyBatch": "runs several stages' verify steps in one JVM for check_vanilla.py",
    "ProtocolMetadata": "registry/tag generator used by generate_protocol.py",
    "MethodTrace": "an agent that notes which of Mojang's methods an oracle runs, for checklist_methods.py",
    "VanillaOracle": "official-codec TCP client used by the `tcp` stage",
    "NetworkRegistries": "the client's registries after configuration, used by item component oracles",
    "EquineOracle": "the horses' and llamas' side of AnimalOracle's scenes",
}

# Repo files (globs relative to the checkout) each oracle reads; a class's closure's
# inputs are part of its cache key. An oracle runs in a directory holding only these,
# so an undeclared read fails, and `--audit` fails on a repo path a source names that
# no declaration covers.
INPUTS = {
    'ArmorWearOracle': ['priv/protocol/tags.json', 'priv/protocol/registries.json'],
    'CommandScriptOracle': ['scripts/command_scripts/*.txt', 'scripts/command_scripts/packs/**/*.*'],
    'CookingExperienceOracle': ['priv/crafting/vanilla_recipes.json'],
    'DamageProtectionOracle': ['priv/protocol/tags.json', 'priv/protocol/registries.json'],
    'FreezingEligibilityOracle': ['priv/protocol/tags.json'],
    'LandingOracle': ['priv/protocol/tags.json'],
    'TagPack': ['priv/protocol/tags.json', 'priv/protocol/registries.json'],
    'PlayerVoidOracle': ['priv/protocol/tags.json', 'priv/protocol/registries.json'],
    'ShapeOracle': ['priv/worldgen/features.json', 'priv/worldgen/placed_features.json',
                    'priv/worldgen/block_state_providers.json', 'priv/worldgen/material_rules.json',
                    'priv/worldgen/noise_settings.json', 'priv/worldgen/processor_lists.json',
                    'priv/worldgen/structure_templates.json', 'scripts/shape_blocks.txt'],
    'TagClassOracle': ['priv/physics/placement.json', 'priv/physics/support.json', 'priv/protocol/tags.json',
                       'priv/worldgen/shapes.json', 'priv/worldgen/survival.json'],
    'VersionMetadata': ['research/server-*.jar'],
}

# Former stage names (merged in VMC-076d) that `--only` still accepts.
ALIASES = {
    **{f'damage_protection_{n}': 'damage_protection' for n in range(1, 10)},
    **{f'player_crafting_{n}': 'player_crafting' for n in range(1, 4)},
    'worldgen_surface': 'worldgen_terrain', 'worldgen_carvers': 'worldgen_terrain',
    # VMC-077d: the per-state fact stages merged into `block_facts`.
    **{name: 'block_facts' for name in ('light_facts', 'block_motion_metadata', 'fluid_metadata',
                                        'fluid_boundary_metadata', 'climb_metadata')},
    'collision_metadata': 'collision_shapes', 'inside_block_metadata': 'fire_geometry',
}

# Oracles that fill every core with their own thread pool. One runs at a time, with
# `-XX:ActiveProcessorCount` set to the cores the run's other jobs leave free.
THREADED = {'SupportOracle', 'ShapeOracle', 'PlacementOracle', 'TagClassOracle'}

# Wall seconds of the heaviest stages (October 2026, five jobs on ten cores), used to
# order a run until `.local/oracle-cache/timings.json` has measured ones; others 15 s.
ESTIMATES = {
    'worldgen_survival': 986, 'placement': 600, 'place': 703, 'worldgen_shapes': 695, 'worldgen_decoration': 671,
    'worldgen_structures': 620, 'support': 534, 'locate': 386, 'worldgen_structure_placement_jigsaw': 327,
    'worldgen_structure_placement': 310, 'worldgen_live_structures': 290, 'spawn': 283, 'world_settings': 185,
    'collision_shapes': 120, 'anvil_content': 143, 'worldgen_structure_placement_pieces': 92,
    'chunk_sections': 90, 'worldgen_live': 88, 'light': 87, 'worldgen_datapack': 82, 'worldgen_biomes': 79,
    'region_files': 72, 'worldgen_decoration_nether': 67, 'player_motion_persistence': 66, 'interaction_range': 64,
    'block_collision': 60, 'crafting': 40, 'worldgen_terrain': 90, 'worldgen_live_structures_nether': 57,
    'worldgen_structure_placement_mansion': 57, 'damage_protection': 40, 'table_menu_click': 56,
    'worldgen_facts': 54, 'world_upgrade': 53, 'item_food': 48, 'potion': 48, 'voxel_intersection': 46,
}

STAGES = [
    ('version', [
        ('regen', 'VersionMetadata', '@version.json'),
        ('same', '@version.json', 'priv/version.json'),
    ]),
    ('world_nbt', [
        ('java', 'WorldNbtOracle', 'generate', '@vanilla', '@world-nbt.json'),
        ('check', 'check_world_nbt.exs', '@world-nbt.json', '@reencoded'),
        ('java', 'WorldNbtOracle', 'verify', '@world-nbt.json', '@reencoded'),
    ]),
    ('region_files', [
        ('java', 'RegionOracle', '@worlds', '@regions.json'),
        ('check', 'check_region.exs', '@regions.json'),
    ]),
    ('chunk_sections', [
        ('java', 'ChunkOracle', 'generate', '@world', '@chunks.json'),
        ('check', 'check_chunk_sections.exs', '@chunks.json', '@encoded'),
        ('java', 'ChunkOracle', 'verify', '@chunks.json', '@encoded'),
    ]),
    ('chunk_view', [
        ('java', 'ChunkViewOracle', '@chunk-view.json'),
        ('check', 'check_chunk_view.exs', '@chunk-view.json'),
    ]),
    ('anvil_content', [
        ('java', 'AnvilContentOracle', 'generate', '@vanilla', '@content.json'),
        ('check', 'check_anvil_content.exs', '@content.json', '@imported'),
        ('java', 'AnvilContentOracle', 'verify', '@content.json', '@imported'),
        ('java', 'AnvilContentOracle', 'export', '@content.json', '@imported/exported-world', '@server'),
    ]),
    # VMC-055b: every living family from a vanilla world to ValiMC and back, in three dimensions.
    ('mob_crossing', [
        ('java', 'MobCrossingOracle', 'generate', '@vanilla', '@mobs.json'),
        ('check', 'check_mob_crossing.exs', '@mobs.json', '@imported'),
        ('java', 'MobCrossingOracle', 'verify', '@mobs.json', '@imported/exported-world', '@server'),
    ]),
    # VMC-055c: players and every file of world data from a vanilla world to ValiMC and back.
    ('world_crossing', [
        ('java', 'WorldCrossingOracle', 'generate', '@vanilla', '@facts.json'),
        ('check', 'check_world_crossing.exs', '@facts.json', '@imported'),
        ('java', 'WorldCrossingOracle', 'verify', '@facts.json', '@imported/exported-world', '@imported/exported-bare',
         '@server'),
    ]),
    ('light', [
        ('java', 'ChunkOracle', 'generate', '@world', '@chunks.json'),
        ('java', 'LightOracle', '@chunks.json', '@light.json', '@light.bin'),
        ('check', 'check_light.exs', '@chunks.json', '@light.json', '@light.bin'),
    ]),
    ('worldgen_random', [
        ('java', 'RandomOracle', '@random.json'),
        ('check', 'check_random.exs', '@random.json'),
    ]),
    ('worldgen_facts', [
        ('regen', 'WorldgenFactsOracle', '@noises.json', '@density_functions.json', '@noise_settings.json',
         '@biome_parameters.json', '@material_rules.json', '@material_conditions.json', '@biomes.json',
         '@carvers.json', '@features.json', '@placed_features.json', '@block_state_providers.json',
         '@feature_order.json', '@dimensions.json'),
        ('same', '@noises.json', 'priv/worldgen/noises.json'),
        ('same', '@density_functions.json', 'priv/worldgen/density_functions.json'),
        ('same', '@noise_settings.json', 'priv/worldgen/noise_settings.json'),
        ('same', '@biome_parameters.json', 'priv/worldgen/biome_parameters.json'),
        ('same', '@material_rules.json', 'priv/worldgen/material_rules.json'),
        ('same', '@material_conditions.json', 'priv/worldgen/material_conditions.json'),
        ('same', '@biomes.json', 'priv/worldgen/biomes.json'),
        ('same', '@carvers.json', 'priv/worldgen/carvers.json'),
        ('same', '@features.json', 'priv/worldgen/features.json'),
        ('same', '@placed_features.json', 'priv/worldgen/placed_features.json'),
        ('same', '@block_state_providers.json', 'priv/worldgen/block_state_providers.json'),
        ('same', '@feature_order.json', 'priv/worldgen/feature_order.json'),
        ('same', '@dimensions.json', 'priv/worldgen/dimensions.json'),
        ('regen', 'StructureTemplateOracle', '@block_transforms.json', '@processor_lists.json'),
        ('same', '@block_transforms.json', 'priv/worldgen/block_transforms.json'),
        ('same', '@processor_lists.json', 'priv/worldgen/processor_lists.json'),
        ('regen', 'StructureOracle', 'facts', '@structures.json', '@structure_sets.json', '@template_pools.json',
         '@structure_templates.json'),
        ('same', '@structures.json', 'priv/worldgen/structures.json'),
        ('same', '@structure_sets.json', 'priv/worldgen/structure_sets.json'),
        ('same', '@template_pools.json', 'priv/worldgen/template_pools.json'),
        ('same', '@structure_templates.json', 'priv/worldgen/structure_templates.json'),
    ]),
    ('worldgen_noise', [
        ('java', 'NoiseOracle', '@noise.json'),
        ('check', 'check_noise.exs', '@noise.json'),
    ]),
    ('worldgen_density', [
        ('java', 'DensityOracle', '@density.json'),
        ('check', 'check_density.exs', '@density.json'),
    ]),
    ('worldgen_biomes', [
        ('java', 'BiomeOracle', 'generate', '@world', '@biomes.json'),
        ('check', 'check_biomes.exs', '@biomes.json'),
    ]),
    # VMC-076d: each chunk filled once and recorded after fill, surface and carvers.
    ('worldgen_terrain', [
        ('java', 'TerrainOracle', 'all', '@terrain.json', '@surface.json', '@carve.json'),
        ('check', 'check_terrain.exs', 'fill', '@terrain.json', 'surface', '@surface.json', 'carve', '@carve.json'),
    ]),
    ('worldgen_survival', [
        ('regen', 'SupportOracle', 'worldgen', '@survival.json'),
        ('same', '@survival.json', 'priv/worldgen/survival.json'),
    ]),
    ('worldgen_shapes', [
        ('regen', 'ShapeOracle', '@shapes.json'),
        ('same', '@shapes.json', 'priv/worldgen/shapes.json'),
        ('java', 'ShapeOracle', 'code', '@shape-code.json'),
        ('check', 'check_shape_code.exs', '@shape-code.json'),
    ]),
    ('worldgen_decoration', [
        ('java', 'DecorationOracle', '@decoration.json',
         'minecraft:ore,minecraft:disk,minecraft:spring_feature,minecraft:simple_block,minecraft:random_selector,'
         'minecraft:simple_random_selector,minecraft:weighted_random_selector,minecraft:random_boolean_selector,'
         'minecraft:sequence,minecraft:block_column,minecraft:lake,minecraft:freeze_top_layer,minecraft:blue_ice,'
         'minecraft:block_blob,minecraft:tree,minecraft:fallen_tree,minecraft:huge_red_mushroom,'
         'minecraft:huge_brown_mushroom,minecraft:bamboo,minecraft:vegetation_patch,'
         'minecraft:waterlogged_vegetation_patch,minecraft:root_system,minecraft:iceberg,minecraft:geode,'
         'minecraft:large_dripstone,minecraft:speleothem_cluster,minecraft:speleothem,minecraft:fossil,'
         'minecraft:monster_room,minecraft:spike,minecraft:overlay,minecraft:template,minecraft:no_op,'
         'minecraft:coral_tree,minecraft:coral_claw,minecraft:underwater_magma,minecraft:multiface_growth,'
         'minecraft:sculk_patch,minecraft:vines'),
        ('check', 'check_decoration.exs', '@decoration.json'),
    ]),
    # VMC-026a: every placed feature of the Nether's and the End's biome sources.
    ('worldgen_decoration_nether', [
        ('java', 'DecorationOracle', '@decoration.json', '*', 'nether'),
        ('check', 'check_decoration.exs', '@decoration.json'),
    ]),
    ('worldgen_decoration_end', [
        ('java', 'DecorationOracle', '@decoration.json', '*', 'end'),
        ('check', 'check_decoration.exs', '@decoration.json'),
    ]),
    ('worldgen_structures', [
        ('java', 'StructureOracle', 'starts', '@starts.json'),
        ('check', 'check_structures.exs', '@starts.json'),
    ]),
    ('world_settings', [
        ('regen', 'WorldSettingsOracle', 'facts', '@world_presets.json'),
        ('same', '@world_presets.json', 'priv/worldgen/world_presets.json'),
        ('java', 'WorldSettingsOracle', 'cases', '@world_settings.json'),
        ('check', 'check_world_settings.exs', '@world_settings.json'),
        ('check', 'export_world_settings.exs', '@exported'),
        ('java', 'WorldSettingsOracle', 'verify', '@exported', '@server'),
    ]),
    # VMC-053: `/place` features, templates, structures and jigsaws with seeded randoms.
    ('place', [
        ('java', 'PlaceOracle', 'cases', '@place.json'),
        ('check', 'check_place.exs', '@place.json'),
    ]),
    # VMC-053o: `/locate structure` over every structure and tag for seeds and positions.
    ('locate', [
        ('java', 'LocateOracle', 'cases', '@locate.json'),
        ('check', 'check_locate.exs', '@locate.json'),
    ]),
    # VMC-025f: decoration with structures placed in their steps, block entities saved as vanilla's.
    ('worldgen_structure_placement', [
        ('java', 'StructurePlacementOracle', '@placement.json',
         'minecraft:desert_pyramid,minecraft:jungle_pyramid,minecraft:swamp_hut,minecraft:buried_treasure,'
         'minecraft:igloo,minecraft:shipwreck,minecraft:shipwreck_beached,minecraft:ocean_ruin_cold,'
         'minecraft:ocean_ruin_warm,minecraft:ruined_portal,minecraft:ruined_portal_desert,'
         'minecraft:ruined_portal_jungle,minecraft:ruined_portal_mountain,minecraft:ruined_portal_ocean,'
         'minecraft:ruined_portal_swamp'),
        ('check', 'check_decoration.exs', '@placement.json', '@ours.json'),
        ('java', 'StructurePlacementOracle', 'verify', '@placement.json', '@ours.json'),
    ]),
    ('worldgen_structure_placement_jigsaw', [
        ('java', 'StructurePlacementOracle', '@placement.json',
         'minecraft:village_plains,minecraft:village_desert,minecraft:village_savanna,minecraft:village_snowy,'
         'minecraft:village_taiga,minecraft:pillager_outpost,minecraft:abandoned_camp_forest,'
         'minecraft:abandoned_camp_savanna,minecraft:abandoned_camp_snowy_taiga,minecraft:ancient_city,'
         'minecraft:trail_ruins,minecraft:trial_chambers'),
        ('check', 'check_decoration.exs', '@placement.json', '@ours.json'),
        ('java', 'StructurePlacementOracle', 'verify', '@placement.json', '@ours.json'),
    ]),
    ('worldgen_structure_placement_pieces', [
        ('java', 'StructurePlacementOracle', '@placement.json',
         'minecraft:mineshaft,minecraft:mineshaft_mesa,minecraft:stronghold,minecraft:monument'),
        ('check', 'check_decoration.exs', '@placement.json', '@ours.json'),
        ('java', 'StructurePlacementOracle', 'verify', '@placement.json', '@ours.json'),
    ]),
    ('worldgen_structure_placement_nether_pieces', [
        ('java', 'StructurePlacementOracle', '@placement.json', 'minecraft:bastion_remnant,minecraft:fortress',
         'nether'),
        ('check', 'check_decoration.exs', '@placement.json', '@ours.json'),
        ('java', 'StructurePlacementOracle', 'verify', '@placement.json', '@ours.json'),
    ]),
    ('worldgen_structure_placement_mansion', [
        ('java', 'StructurePlacementOracle', '@placement.json', 'minecraft:mansion'),
        ('check', 'check_decoration.exs', '@placement.json', '@ours.json'),
        ('java', 'StructurePlacementOracle', 'verify', '@placement.json', '@ours.json'),
    ]),
    ('worldgen_structure_placement_nether', [
        ('java', 'StructurePlacementOracle', '@placement.json', 'minecraft:ruined_portal_nether,minecraft:nether_fossil',
         'nether'),
        ('check', 'check_decoration.exs', '@placement.json', '@ours.json'),
        ('java', 'StructurePlacementOracle', 'verify', '@placement.json', '@ours.json'),
    ]),
    ('worldgen_structure_placement_end', [
        ('java', 'StructurePlacementOracle', '@placement.json', 'minecraft:end_city', 'end'),
        ('check', 'check_decoration.exs', '@placement.json', '@ours.json'),
        ('java', 'StructurePlacementOracle', 'verify', '@placement.json', '@ours.json'),
    ]),
    # VMC-028d: a 26.2 world (made from AnvilContentOracle's) and a case for each
    # fix, upgraded by ValiMC as vanilla's fixer upgrades them; the world imports.
    ('world_upgrade', [
        ('java', 'AnvilContentOracle', 'generate', '@vanilla', '@content.json'),
        ('check', 'older_world.exs', '@content.json', '@older', '@older-cases.json'),
        ('java', 'DataFixOracle', '@older-cases.json', '@upgrade.json'),
        ('check', 'check_data_fix.exs', '@upgrade.json', '@content.json', '@older', '@imported'),
    ]),
    # VMC-054c: structure files, read and written.
    ('structure_files', [
        ('java', 'StructureFileOracle', '@files.json'),
        ('check', 'check_structure_files.exs', '@files.json'),
    ]),
    ('worldgen_datapack', [
        ('java', 'DatapackOracle', 'make', '@world/datapacks/sample'),
        ('java', 'DecorationOracle', '@live.json', '*', 'live', 'pack', '--packs', '@world/datapacks/sample'),
        ('check', 'datapack_facts.exs', '@world'),
        ('app', 'check_live_decoration.exs', '@live.json', '@world'),
    ]),
    ('worldgen_live', [
        ('java', 'DecorationOracle', '@live.json', '*', 'live'),
        ('app', 'check_live_decoration.exs', '@live.json'),
    ]),
    # VMC-010f: the English strings the console prints feedback with.
    ('language', [
        ('regen', 'LanguageOracle', '@en_us.json'),
        ('same', '@en_us.json', 'priv/lang/en_us.json'),
    ]),
    # VMC-026b: the Nether's and the End's live generation, region by region.
    ('worldgen_live_nether', [
        ('java', 'DecorationOracle', '@live.json', '*', 'nether', 'live'),
        ('app', 'check_live_decoration.exs', '@live.json'),
    ]),
    ('worldgen_live_end', [
        ('java', 'DecorationOracle', '@live.json', '*', 'end', 'live'),
        ('app', 'check_live_decoration.exs', '@live.json'),
    ]),
    # VMC-025f5: live generation with structures, region by region, over regions that each
    # family's structures cross.
    ('worldgen_live_structures', [
        ('java', 'StructurePlacementOracle', '@live.json', 'live'),
        ('app', 'check_live_decoration.exs', '@live.json', '--ours', '@ours.json'),
        ('java', 'StructurePlacementOracle', 'verify-live', '@live.json', '@ours.json'),
    ]),
    ('worldgen_live_structures_nether', [
        ('java', 'StructurePlacementOracle', '@live.json', 'live', 'nether'),
        ('app', 'check_live_decoration.exs', '@live.json', '--ours', '@ours.json'),
        ('java', 'StructurePlacementOracle', 'verify-live', '@live.json', '@ours.json'),
    ]),
    ('worldgen_live_structures_end', [
        ('java', 'StructurePlacementOracle', '@live.json', 'live', 'end'),
        ('app', 'check_live_decoration.exs', '@live.json', '--ours', '@ours.json'),
        ('java', 'StructurePlacementOracle', 'verify-live', '@live.json', '@ours.json'),
    ]),
    # VMC-026b2: nether portal shapes, fire placement, rectangles, search and creation.
    ('portals', [
        ('java', 'PortalOracle', '@portals.json'),
        ('check', 'check_portals.exs', '@portals.json'),
    ]),
    ('commands', [
        ('regen', 'CommandTreeOracle', 'tree', '@tree.json'),
        ('same', '@tree.json', 'priv/commands/tree.json'),
        ('regen', 'CommandTreeOracle', 'facts', '@facts.json'),
        ('same', '@facts.json', 'priv/commands/facts.json'),
        ('java', 'CommandTreeOracle', 'cases', '@cases.json'),
        ('check', 'check_commands.exs', '@cases.json', '@graphs', '@results.json'),
        ('java', 'CommandTreeOracle', 'verify', '@graphs', '@results.json'),
    ]),
    # VMC-053q: command scripts on vanilla's own server and on ValiMC.
    ('command_scripts', [
        ('java', 'CommandScriptOracle', '@vanilla', '@scripts.json'),
        ('app', 'check_command_scripts.exs', '@scripts.json'),
    ]),
    # VMC-053q1: what vanilla saves of each entity and block entity type.
    ('saved_data', [
        ('regen', 'SavedDataOracle', '@dir', '@saved.json'),
        ('same', '@saved.json', 'priv/registry/saved_data.json'),
    ]),
    ('block_registry', [
        ('regen', 'BlockRegistryMetadata', '@block-registry.json'),
        ('same', '@block-registry.json', 'priv/registry/blocks.json'),
    ]),
    # VMC-077d: every per-state fact (flags, shapes, motion, fluids, light, ...) in one table.
    ('block_facts', [
        ('regen', 'BlockFactsOracle', '@block-facts.json'),
        ('same', '@block-facts.json', 'priv/registry/block_facts.json'),
    ]),
    # VMC-043a: every entity type's facts (category, size, attributes, loot, spawning, tracking).
    ('dragon_arena', [
        ('java', 'DragonArenaOracle', '@dragon-arena.json'),
        ('check', 'check_dragon_arena.exs', '@dragon-arena.json'),
    ]),
    ('dragon_actor', [
        ('java', 'DragonActorOracle', '@dragon-actor.json'),
        ('check', 'check_dragon_actor.exs', '@dragon-actor.json'),
    ]),
    ('dragon_damage', [
        ('java', 'DragonDamageOracle', '@dragon-damage.json'),
        ('check', 'check_dragon_damage.exs', '@dragon-damage.json'),
    ]),
    ('dragon_phases', [
        ('java', 'DragonPhaseOracle', '@dragon-phases.json'),
        ('check', 'check_dragon_phases.exs', '@dragon-phases.json'),
    ]),
    ('dragon_flight', [
        ('regen', 'DragonFlightOracle', 'facts', '@dragon-facts.json'),
        ('same', '@dragon-facts.json', 'priv/registry/dragon_facts.json'),
        ('java', 'DragonFlightOracle', 'cases', '@dragon-flight.json'),
        ('check', 'check_dragon_flight.exs', '@dragon-flight.json'),
    ]),
    ('end_crystal', [
        ('java', 'EndCrystalOracle', '@end-crystal.json'),
        ('check', 'check_end_crystal.exs', '@end-crystal.json'),
    ]),
    ('entity_facts', [
        ('regen', 'EntityOracle', 'facts', '@entity-facts.json'),
        ('same', '@entity-facts.json', 'priv/registry/entity_facts.json'),
    ]),
    # VMC-037n: weapon and shield components, the player's base attributes, mob experience.
    ('combat_facts', [
        ('regen', 'CombatOracle', 'facts', '@combat-facts.json'),
        ('same', '@combat-facts.json', 'priv/registry/combat_facts.json'),
    ]),
    # VMC-037q: the spear's jab and charge, and Lunge.
    ('spears', [
        ('java', 'CombatOracle', 'spears', '@spears.json'),
        ('check', 'check_spears.exs', '@spears.json'),
    ]),
    ('combat_packets', [
        ('java', 'CombatOracle', 'packets', '@combat-packets.json'),
        ('check', 'check_combat_packets.exs', '@combat-packets.json'),
    ]),
    # VMC-037n: Player.attack on zombies and Zombie.doHurtTarget on players;
    # VMC-044d6: a held totem saving a mob or a player, `/kill` not saved.
    ('combat', [
        ('java', 'CombatOracle', 'cases', '@combat-cases.json'),
        ('check', 'check_combat.exs', '@combat-cases.json'),
    ]),
    ('enchantments', [
        ('regen', 'EnchantmentMetadata', '@enchantments.json'),
        ('same', '@enchantments.json', 'priv/registry/enchantments.json'),
    ]),
    ('client_tick', [
        ('java', 'ClientTickOracle', '@client-ticks.json'),
        ('check', 'check_client_tick.exs', '@client-ticks.json'),
    ]),
    ('player_fall', [
        ('java', 'PlayerFallOracle', '@player-fall.json'),
        ('check', 'check_player_fall.exs', '@player-fall.json'),
    ]),
    ('fall_damage', [
        ('java', 'FallDamageOracle', '@fall-damage.json'),
        ('check', 'check_fall_damage.exs', '@fall-damage.json'),
    ]),
    ('landing', [
        ('java', 'LandingOracle', '@landing-cases.json'),
        ('check', 'check_landing.exs', '@landing-cases.json'),
    ]),
    ('mining', [
        ('java', 'MiningOracle', '@mining-cases.json', '@mining-ticks.json'),
        ('check', 'check_mining.exs', '@mining-cases.json', '@mining-ticks.json'),
    ]),
    ('mining_tool', [
        ('java', 'MiningToolOracle', '@mining-tools.json', '@mining-tool-cases.json'),
        ('same', '@mining-tools.json', 'priv/physics/mining_tools.json'),
        ('check', 'check_mining_tools.exs', '@mining-tools.json', '@mining-tool-cases.json'),
    ]),
    ('player_mining', [
        ('java', 'PlayerMiningOracle', '@player-mining.json'),
        ('check', 'check_player_mining.exs', '@player-mining.json'),
    ]),
    ('tool_durability', [
        ('java', 'ToolDurabilityOracle', '@tool-durability.json'),
        ('check', 'check_tool_durability.exs', '@tool-durability.json'),
    ]),
    ('mining_attempt', [
        ('java', 'MiningAttemptOracle', '@mining-attempt.json'),
        ('check', 'check_mining_attempt.exs', '@mining-attempt.json'),
    ]),
    ('placement', [
        ('java', 'PlacementOracle', '@placement.json', '@placement-cases.json'),
        ('same', '@placement.json', 'priv/physics/placement.json'),
        ('java', 'PlacementConsumptionOracle', '@placement.json', '@placement-consumption.json'),
        ('check', 'check_placement.exs', '@placement.json', '@placement-cases.json'),
        ('check', 'check_placement_consumption.exs', '@placement-consumption.json'),
    ]),
    # VMC-076d: every source matrix, without and with Resistance 1, in one oracle run.
    ('damage_protection', [
        ('java', 'DamageProtectionOracle', 'all', '@damage-protection.json'),
        ('check', 'check_damage_protection.exs', '@damage-protection.json'),
    ]),
    ('damage_immunity', [
        ('java', 'DamageImmunityOracle', '@damage-immunity.json'),
        ('check', 'check_damage_immunity.exs', '@damage-immunity.json'),
    ]),
    ('status_effect', [
        ('java', 'StatusEffectOracle', '@status-effect.json'),
        ('check', 'check_status_effect.exs', '@status-effect.json'),
    ]),
    ('player_effect_map', [
        ('java', 'PlayerEffectMapOracle', '@player-effects.json'),
        ('check', 'check_player_effects.exs', '@player-effects.json'),
    ]),
    ('status_effect_packet', [
        ('java', 'StatusEffectPacketOracle', '@effect-types.json', '@effect-packets.json'),
        ('same', '@effect-types.json', 'priv/protocol/status_effects.json'),
        ('check', 'check_status_effect_packets.exs', '@effect-types.json', '@effect-packets.json', '@effect-encoded.json'),
        ('java', 'StatusEffectPacketOracle', 'verify', '@effect-encoded.json'),
    ]),
    ('status_damage', [
        ('java', 'StatusDamageOracle', '@status-damage.json', '@status-damage-cases.json'),
        ('same', '@status-damage.json', 'priv/protocol/status_damage.json'),
        ('check', 'check_status_damage.exs', '@status-damage.json', '@status-damage-cases.json'),
    ]),
    ('armor_wear', [
        ('java', 'ArmorWearOracle', '@armor-wear-facts.json', '@armor-wear-cases.json'),
        ('check', 'check_armor_wear.exs', '@armor-wear-facts.json', '@armor-wear-cases.json'),
    ]),
    ('armor_damage', [
        ('java', 'ArmorDamageOracle', '@armor-damage.json'),
        ('check', 'check_armor_damage.exs', '@armor-damage.json'),
    ]),
    ('player_armor', [
        ('java', 'PlayerArmorOracle', '@player-armor-cases.json'),
        ('check', 'check_player_armor.exs', '@player-armor-cases.json'),
    ]),
    ('burning', [
        ('java', 'BurningOracle', '@burning.json'),
        ('check', 'check_burning.exs', '@burning.json'),
    ]),
    ('fire_contact', [
        ('java', 'FireContactOracle', '@fire-contacts.json'),
        ('check', 'check_fire_contacts.exs', '@fire-contacts.json'),
    ]),
    ('fire_geometry', [
        ('java', 'FireGeometryOracle', '@fire-geometry.json'),
        ('check', 'check_fire_contacts.exs', '@fire-geometry.json'),
    ]),
    ('heightmap', [
        ('java', 'HeightmapOracle', '@heightmap-cases.json'),
        ('check', 'check_heightmaps.exs', '@heightmap-cases.json'),
        ('check', 'check_chunk_heightmaps.exs', '@heightmap-cases.json', '@chunk-heightmaps.json'),
        ('java', 'HeightmapPacketOracle', '@chunk-heightmaps.json'),
    ]),
    ('sky_column', [
        ('java', 'SkyColumnOracle', '@sky-cases.json'),
        ('check', 'check_sky_columns.exs', '@sky-cases.json'),
    ]),
    ('flat_climate', [
        ('java', 'FlatClimateOracle', '@flat-climate-facts.json', '@flat-climate-cases.json'),
        ('check', 'check_flat_climate.exs', '@flat-climate-facts.json', '@flat-climate-cases.json'),
    ]),
    ('rain_contact', [
        ('java', 'RainContactOracle', '@rain-cases.json'),
        ('check', 'check_rain_contact.exs', '@rain-cases.json'),
    ]),
    ('block_hazard', [
        ('java', 'BlockHazardOracle', '@block-hazard-cases.json'),
        ('check', 'check_block_hazards.exs', '@block-hazard-cases.json'),
    ]),
    ('hazard_geometry', [
        ('java', 'HazardGeometryOracle', '@hazard-geometry.json'),
        ('check', 'check_hazard_geometry.exs', '@hazard-geometry.json'),
    ]),
    ('player_health', [
        ('java', 'PlayerHealthOracle', '@player-health.json'),
        ('check', 'check_player_health.exs', '@player-health.json'),
    ]),
    ('player_void', [
        ('java', 'PlayerVoidOracle', '@player-void.json'),
        ('check', 'check_player_void.exs', '@player-void.json'),
    ]),
    ('player_food', [
        ('java', 'PlayerFoodOracle', '@player-food.json'),
        ('check', 'check_player_food.exs', '@player-food.json'),
    ]),
    ('movement_food', [
        ('java', 'MovementFoodOracle', '@movement-food.json'),
        ('check', 'check_movement_food.exs', '@movement-food.json'),
    ]),
    ('player_life', [
        ('java', 'PlayerLifeOracle', '@player-life.json'),
        ('check', 'check_player_life.exs', '@player-life.json', '@player-life-encoded.json'),
        ('java', 'PlayerLifeOracle', 'verify', '@player-life-encoded.json'),
    ]),
    ('damage_message', [
        ('java', 'DamageMessageOracle', '@message-cases.json'),
        ('check', 'check_damage_messages.exs', '@message-cases.json', '@message-encoded.json'),
        ('java', 'DamageMessageOracle', 'verify', '@message-encoded.json'),
    ]),
    ('combat_log', [
        ('java', 'CombatLogOracle', '@combat-log.json'),
        ('check', 'check_combat_log.exs', '@combat-log.json'),
    ]),
    ('death_inventory', [
        ('java', 'DeathInventoryOracle', '@death-inventory.json'),
        ('check', 'check_death_inventory.exs', '@death-inventory.json'),
    ]),
    ('air_motion', [
        ('java', 'AirMotionOracle', '@air-motion.json'),
        ('check', 'check_air_motion.exs', '@air-motion.json'),
    ]),
    ('collision_response', [
        ('java', 'CollisionResponseOracle', '@collision-response.json'),
        ('check', 'check_collision_response.exs', '@collision-response.json'),
    ]),
    ('fluid_flow', [
        ('java', 'FluidFlowOracle', '@fluid-flows.json'),
        ('check', 'check_fluid_flow.exs', '@fluid-flows.json'),
    ]),
    ('fluid_current', [
        ('java', 'FluidCurrentOracle', '@fluid-currents.json'),
        ('check', 'check_fluid_currents.exs', '@fluid-currents.json'),
    ]),
    ('item_current', [
        ('java', 'ItemCurrentOracle', '@item-currents.json'),
        ('check', 'check_item_currents.exs', '@item-currents.json'),
    ]),
    ('fluid_contact', [
        ('java', 'FluidContactOracle', '@fluid-contacts.json'),
        ('check', 'check_fluid_contact.exs', '@fluid-contacts.json'),
    ]),
    ('fluid_eye', [
        ('java', 'FluidEyeOracle', '@fluid-eyes.json'),
        ('check', 'check_fluid_eye.exs', '@fluid-eyes.json'),
    ]),
    ('swimming', [
        ('java', 'SwimmingOracle', '@swimming.json'),
        ('check', 'check_swimming.exs', '@swimming.json'),
    ]),
    ('swim_steering', [
        ('java', 'SwimSteeringOracle', '@swim-steering.json'),
        ('check', 'check_swim_steering.exs', '@swim-steering.json'),
    ]),
    ('climb_motion', [
        ('java', 'ClimbMotionOracle', '@climb-motion.json'),
        ('check', 'check_climb_motion.exs', '@climb-motion.json'),
    ]),
    ('climb_contact', [
        ('java', 'ClimbContactOracle', '@climb-contacts.json'),
        ('check', 'check_climb_contact.exs', '@climb-contacts.json'),
    ]),
    ('fluid_travel', [
        ('java', 'FluidTravelOracle', '@fluid-travel.json'),
        ('check', 'check_fluid_travel.exs', '@fluid-travel.json'),
    ]),
    ('fluid_input', [
        ('java', 'FluidInputOracle', '@fluid-input.json'),
        ('check', 'check_fluid_input.exs', '@fluid-input.json'),
    ]),
    ('body_sweep', [
        ('java', 'BodySweepOracle', '@body-sweep.json'),
        ('check', 'check_body_sweep.exs', '@body-sweep.json'),
    ]),
    ('swept_contact', [
        ('java', 'SweptContactOracle', '@swept-contact.json'),
        ('check', 'check_swept_contact.exs', '@swept-contact.json'),
    ]),
    ('stuck_contact', [
        ('java', 'StuckContactOracle', '@stuck-contact.json'),
        ('check', 'check_stuck_contact.exs', '@stuck-contact.json'),
    ]),
    ('stuck_paths', [
        ('java', 'StuckPathsOracle', '@stuck-paths.json'),
        ('check', 'check_stuck_contact.exs', '@stuck-paths.json'),
    ]),
    ('movement_paths', [
        ('java', 'MovementPathsOracle', '@movement-paths.json'),
        ('check', 'check_movement_paths.exs', '@movement-paths.json'),
    ]),
    ('sneak_edges', [
        ('java', 'SneakEdgesOracle', '@sneak-edges.json'),
        ('check', 'check_sneak_edges.exs', '@sneak-edges.json'),
    ]),
    ('stuck_motion', [
        ('java', 'StuckMotionOracle', '@stuck-motion.json'),
        ('check', 'check_stuck_motion.exs', '@stuck-motion.json'),
    ]),
    ('player_kinetics', [
        ('java', 'PlayerKineticsOracle', '@player-kinetics.json'),
        ('check', 'check_player_kinetics.exs', '@player-kinetics.json'),
    ]),
    ('glide', [
        ('java', 'GlideOracle', '@glide.json'),
        ('check', 'check_glide.exs', '@glide.json'),
    ]),
    ('beacons', [
        ('java', 'BeaconOracle', '@beacons.json'),
        ('check', 'check_beacons.exs', '@beacons.json'),
    ]),
    ('springs', [
        ('java', 'SpringsOracle', '@springs.json'),
        ('check', 'check_springs.exs', '@springs.json'),
    ]),
    ('hives', [
        ('java', 'HiveOracle', '@hives.json'),
        ('check', 'check_hives.exs', '@hives.json'),
    ]),
    ('player_motion_persistence', [
        ('java', 'PlayerMotionPersistenceOracle', '@player-motion-save.json'),
        ('check', 'check_player_motion_persistence.exs', '@player-motion-save.json'),
    ]),
    ('player_freeze', [
        ('java', 'PlayerFreezeOracle', '@player-freeze.json'),
        ('check', 'check_player_freeze.exs', '@player-freeze.json'),
    ]),
    ('freezing_eligibility', [
        ('java', 'FreezingEligibilityOracle', '@freezing-eligibility.json'),
        ('check', 'check_freezing_eligibility.exs', '@freezing-eligibility.json'),
    ]),
    ('player_air', [
        ('java', 'PlayerAirOracle', '@air-supply.json'),
        ('check', 'check_player_air.exs', '@air-supply.json'),
    ]),
    ('status_air', [
        ('java', 'StatusAirOracle', '@status-air.json'),
        ('check', 'check_status_air.exs', '@status-air.json'),
    ]),
    ('periodic_effect', [
        ('java', 'PeriodicEffectOracle', '@periodic-effects.json'),
        ('check', 'check_periodic_effects.exs', '@periodic-effects.json'),
    ]),
    ('consumable_removal', [
        ('java', 'ConsumableRemovalOracle', '@consumable-removal.json'),
        ('check', 'check_consumable_removal.exs', '@consumable-removal.json'),
    ]),
    ('consume_status', [
        ('java', 'ConsumeStatusOracle', '@consume-status-facts.json', '@consume-status.json'),
        ('same', '@consume-status-facts.json', 'priv/protocol/consume_status.json'),
        ('check', 'check_consume_status.exs', '@consume-status-facts.json', '@consume-status.json'),
    ]),
    ('nausea', [
        ('java', 'NauseaOracle', '@nausea.json'),
        ('check', 'check_nausea.exs', '@nausea.json'),
    ]),
    ('jump_boost', [
        ('java', 'JumpBoostOracle', '@jump-boost.json'),
        ('check', 'check_jump_boost.exs', '@jump-boost.json'),
    ]),
    ('gravity_effect', [
        ('java', 'GravityEffectOracle', '@gravity-effects.json'),
        ('check', 'check_gravity_effects.exs', '@gravity-effects.json'),
    ]),
    ('chest_menu', [
        ('java', 'ChestMenuOracle', '@chest-menu.json'),
        ('check', 'check_chest_menu.exs', '@chest-menu.json'),
    ]),
    ('chest_click', [
        ('java', 'ChestClickOracle', '@chest-click.json'),
        ('check', 'check_chest_click.exs', '@chest-click.json'),
    ]),
    # VMC-046c3: clicks in the menu of a horse or a llama.
    ('mount_menu', [
        ('java', 'MountMenuOracle', '@mount-menu.json'),
        ('check', 'check_mount_menu.exs', '@mount-menu.json'),
    ]),
    ('bundle', [
        ('java', 'BundleOracle', '@bundle.json'),
        ('check', 'check_bundle.exs', '@bundle.json'),
    ]),
    # VMC-051f1: a loom's clicks and buttons, copied banners and shields.
    ('loom', [
        ('java', 'LoomOracle', '@loom.json'),
        ('check', 'check_loom.exs', '@loom.json'),
    ]),
    # VMC-008a: the recipes of random data packs, and what their work blocks make.
    ('pack_recipes', [
        ('java', 'PackRecipesOracle', '@pack-recipes.json'),
        ('check', 'check_pack_recipes.exs', '@pack-recipes.json'),
    ]),
    # VMC-008b1: the tags random data packs make of every registry, and the packet with them.
    ('pack_tags', [
        ('regen', 'TagFilesOracle', '@tag-files.json', '@server-tags.json'),
        ('same', '@tag-files.json', 'priv/registry/tag_files.json'),
        ('same', '@server-tags.json', 'priv/registry/server_tags.json'),
        ('java', 'PackTagsOracle', '@pack-tags.json'),
        ('check', 'check_pack_tags.exs', '@pack-tags.json'),
    ]),
    # VMC-008b2: the tags that definitions name, for the facts made of them.
    ('tag_sources', [
        ('regen', 'TagSourcesOracle', '@tag-sources.json'),
        ('same', '@tag-sources.json', 'priv/registry/tag_sources.json'),
    ]),
    # VMC-008b4: the tags vanilla's server code names, which ours names too or accounts for.
    ('tag_uses', [
        ('java', 'TagUsesOracle', '@tag-uses.json'),
        ('check', 'check_tag_uses.exs', '@tag-uses.json'),
    ]),
    # VMC-008b3: which states stand in for others where a tag decides in the tables of support,
    # shape updates and placement; and those tables under a pack's tags.
    ('tag_classes', [
        ('java', 'TagClassOracle', '@tag-classes.json'),
        ('same', '@tag-classes.json', 'priv/physics/tag_classes.json'),
        ('java', 'TagPack', 'make', '@world/datapacks/tags', '7'),
        ('java', 'TagPack', 'run', '@world/datapacks/tags', 'TagClassOracle', '@tag-cases.json', 'cases'),
        ('check', 'with_tag_pack.exs', '@world', 'check_tag_classes.exs', '@tag-cases.json'),
    ]),
    # VMC-034p: a stonecutter's menu, and the recipes a client holds for its work blocks.
    ('stonecutter', [
        ('java', 'StonecutterOracle', '@stonecutter.json', '@stonecutter-packet.txt'),
        ('check', 'check_stonecutter.exs', '@stonecutter.json', '@stonecutter-packet.txt'),
    ]),
    # VMC-051f2: what a container's lock reads as and which stacks open it.
    ('locks', [
        ('java', 'LockOracle', '@locks.json'),
        ('check', 'check_locks.exs', '@locks.json'),
    ]),
    ('chest_access', [
        ('java', 'ChestAccessOracle', '@chest-access.json'),
        ('check', 'check_chest_access.exs', '@chest-access.json'),
    ]),
    ('chest_block_entity', [
        ('java', 'ChestBlockEntityOracle', '@chest-entities.json'),
        ('check', 'check_chest_block_entity.exs', '@chest-entities.json', '@chest-chunks.json'),
        ('java', 'ChestBlockEntityOracle', '@chest-entities.json', '@chest-chunks.json'),
    ]),
    ('block_entities', [
        ('regen', 'BlockEntityOracle', '@block-entities.json'),
        ('same', '@block-entities.json', 'priv/physics/block_entities.json'),
    ]),
    ('random_ticking', [
        ('regen', 'RandomTickOracle', '@random-ticking.json'),
        ('same', '@random-ticking.json', 'priv/physics/random_ticking.json'),
    ]),
    ('support', [
        ('java', 'SupportOracle', '@support.json', '@support-cases.json'),
        ('same', '@support.json', 'priv/physics/support.json'),
        ('check', 'check_support.exs', '@support-cases.json'),
    ]),
    # VMC-077m: vanilla's updater, wire evaluator and source hooks on random scenes.
    ('redstone_wire', [
        ('java', 'RedstoneWireOracle', '@redstone-wire.json'),
        ('check', 'check_wire.exs', '@redstone-wire.json'),
    ]),
    # VMC-047a: redstone's components, power and the day cycle daylight detectors read.
    ('redstone', [
        ('regen', 'RedstoneOracle', 'facts', '@redstone.json'),
        ('same', '@redstone.json', 'priv/physics/redstone.json'),
        ('java', 'RedstoneOracle', 'day', '@day.json'),
        ('java', 'RedstoneOracle', 'scenes', '@redstone-scenes.json'),
        ('check', 'check_redstone.exs', '@redstone-scenes.json', '@day.json'),
    ]),
    # VMC-046b1: rails: their shapes, survival, power, and detector rails under minecarts.
    ('rails', [
        ('java', 'RailOracle', '@rail-scenes.json'),
        ('check', 'check_redstone.exs', '@rail-scenes.json'),
    ]),
    # VMC-048b: pistons and moving blocks on the block-update engine (block events, moving
    # pistons' block entities and their ticks, pushes, pulls and short-pulse drops) and what
    # moving blocks do to entities in the kernel.
    ('pistons', [
        ('java', 'PistonOracle', 'scenes', '@piston-scenes.json', '200', '48201'),
        ('check', 'check_pistons.exs', '@piston-scenes.json'),
        ('java', 'PistonOracle', 'pushes', '@piston-pushes.json', '400', '48202'),
        ('check', 'check_piston_pushes.exs', '@piston-pushes.json'),
    ]),
    # VMC-049a: hoppers moving items (chains, hopper-fed furnaces, item entities they take, hopper minecarts),
    # tick by tick.
    ('hoppers', [
        ('java', 'HopperOracle', 'scenes', '@hopper-scenes.json', '200', '49001'),
        ('check', 'check_hoppers.exs', '@hopper-scenes.json'),
    ]),
    # VMC-049a, VMC-034z: which behaviour a dispenser has for each item, and what comes of one of
    # every item and of what changes the block in front, in a live section; what each arrow is.
    ('dispensers', [
        ('regen', 'DispenserOracle', 'facts', '@dispensers.json'),
        ('same', '@dispensers.json', 'priv/physics/dispensers.json'),
        ('java', 'DispenserOracle', 'cases', '@dispenser-cases.json'),
        ('app', 'check_dispensers.exs', '@dispenser-cases.json'),
    ]),
    # VMC-039a, VMC-039b: what grows by random ticks and bone meal on the block-update engine
    # (crops, stems, cane, cactus, farmland, saplings, grass, Nether, water and the other plants);
    # the tree growers and saplings' trees; what bone meal places through the generator; the
    # tools' block transformers (tilling).
    ('growth', [
        ('regen', 'GrowthOracle', 'facts', '@growth.json'),
        ('same', '@growth.json', 'priv/physics/growth.json'),
        ('regen', 'GrowthOracle', 'transformers', '@block-transformers.json'),
        ('same', '@block-transformers.json', 'priv/physics/block_transformers.json'),
        ('java', 'GrowthOracle', 'scenes', '@growth-scenes.json'),
        ('check', 'check_growth.exs', '@growth-scenes.json'),
        ('java', 'GrowthOracle', 'trees', '@growth-trees.json'),
        ('check', 'check_growth_trees.exs', '@growth-trees.json'),
        ('java', 'GrowthOracle', 'features', '@growth-features.json'),
        ('check', 'check_growth_trees.exs', '@growth-features.json'),
    ]),
    # VMC-037q: frosted ice (Frost Walker's) aging and melting on the block-update engine.
    ('frosted_ice', [
        ('java', 'GrowthOracle', 'ice', '@frosted-ice.json'),
        ('check', 'check_growth.exs', '@frosted-ice.json'),
    ]),
    # VMC-031a: water and lava on the block-update engine; buckets' facts and clip.
    ('fluids', [
        ('regen', 'FluidOracle', 'facts', '@fluids.json'),
        ('same', '@fluids.json', 'priv/physics/fluids.json'),
        ('regen', 'FluidOracle', 'outlines', '@outlines.json'),
        ('same', '@outlines.json', 'priv/physics/outlines.json'),
        ('java', 'FluidOracle', 'scenes', '@fluid-scenes.json'),
        ('check', 'check_fluids.exs', '@fluid-scenes.json'),
        ('java', 'FluidOracle', 'clips', '@clips.json'),
        ('check', 'check_clips.exs', '@clips.json'),
    ]),
    # VMC-031c: what burns, and whole fires on the block-update engine.
    ('fire', [
        ('regen', 'FireOracle', 'facts', '@fire.json'),
        ('same', '@fire.json', 'priv/physics/fire.json'),
        ('java', 'FireOracle', 'scenes', '@fire-scenes.json'),
        ('check', 'check_fluids.exs', '@fire-scenes.json'),
    ]),
    # VMC-039d: rain and snow on the ground, ice, cauldrons, thunder's rolls and bolts on the
    # block-update engine; where a bolt falls.
    ('storms', [
        ('java', 'StormOracle', 'scenes', '@storm-scenes.json'),
        ('check', 'check_fluids.exs', '@storm-scenes.json'),
        ('java', 'StormOracle', 'strikes', '@strikes.json'),
        ('check', 'check_strikes.exs', '@strikes.json'),
    ]),
    # VMC-031d: leaves, copper, mushrooms, vines, chorus, dripstone, scaffolding, sponges,
    # suspicious sand, eyeblossoms and creaking hearts on the block-update engine.
    ('wild', [
        ('java', 'WildOracle', '@wild-scenes.json'),
        ('check', 'check_fluids.exs', '@wild-scenes.json'),
    ]),
    # VMC-051e: game events' facts, sensors, shriekers and what listens to them in a live
    # group, and catalysts' charges on the block-update engine.
    ('vibrations', [
        ('regen', 'VibrationOracle', 'facts', '@game-events.json'),
        ('same', '@game-events.json', 'priv/physics/game_events.json'),
        ('java', 'VibrationOracle', 'scenes', '@vibration-scenes.json'),
        ('check', 'check_vibrations.exs', '@vibration-scenes.json'),
        ('java', 'VibrationOracle', 'spread', '@sculk-scenes.json'),
        ('check', 'check_fluids.exs', '@sculk-scenes.json'),
    ]),
    ('chest_opening', [
        ('java', 'ChestOpeningOracle', '@chest-opening.json'),
        ('check', 'check_chest_opening.exs', '@chest-opening.json'),
    ]),
    ('chest_view', [
        ('java', 'ChestViewOracle', '@chest-view.json'),
        ('check', 'check_chest_view.exs', '@chest-view.json'),
    ]),
    ('chest_sound', [
        ('java', 'ChestSoundOracle', '@chest-sound.json'),
        ('check', 'check_chest_sounds.exs', '@chest-sound.json'),
    ]),
    ('chest_placement', [
        ('java', 'ChestPlacementOracle', '@chest-placement.json'),
        ('check', 'check_chest_placement.exs', '@chest-placement.json'),
    ]),
    # VMC-032c4: copper's weathering ages, next blocks and waxed forms; a weathering copper
    # chest's random tick among copper neighbours.
    ('copper', [
        ('regen', 'CopperOracle', 'facts', '@copper.json'),
        ('same', '@copper.json', 'priv/physics/copper.json'),
        ('java', 'CopperOracle', 'cases', '@copper-cases.json'),
        ('check', 'check_copper.exs', '@copper-cases.json'),
    ]),
    # VMC-032c6a: the jukebox songs' facts; decorated pots' and jukeboxes' uses and each
    # song's notes and stop.
    ('pot_jukebox', [
        ('regen', 'PotJukeboxOracle', 'facts', '@jukebox_songs.json'),
        ('same', '@jukebox_songs.json', 'priv/physics/jukebox_songs.json'),
        ('java', 'PotJukeboxOracle', 'cases', '@pot-jukebox-cases.json'),
        ('check', 'check_pot_jukebox.exs', '@pot-jukebox-cases.json'),
        # VMC-110: the playlist of the chest on it.
        ('java', 'PotJukeboxOracle', 'playlists', '@jukebox-playlists.json'),
        ('check', 'check_playlists.exs', '@jukebox-playlists.json'),
    ]),
    # VMC-005e: what a hand does to cakes, flower pots, cauldrons and redstone ore.
    ('hand_use', [
        ('java', 'HandUseOracle', 'cases', '@hand-use-cases.json'),
        ('check', 'check_hand_use.exs', '@hand-use-cases.json'),
    ]),
    # VMC-032c6b: chiseled bookshelves' and shelves' hit slots, uses, hotbar swaps and
    # comparator outputs.
    ('shelves', [
        ('java', 'ShelfOracle', 'cases', '@shelf-cases.json'),
        ('check', 'check_shelves.exs', '@shelf-cases.json'),
    ]),
    # VMC-032c6c: lectern uses, menu buttons, page pulses and comparator outputs.
    ('lectern', [
        ('java', 'LecternOracle', 'cases', '@lectern-cases.json'),
        ('check', 'check_lectern.exs', '@lectern-cases.json'),
    ]),
    # VMC-051a: signs as stored, used, written on and placed.
    ('signs', [
        ('java', 'SignOracle', 'cases', '@signs.json'),
        ('check', 'check_signs.exs', '@signs.json'),
    ]),
    # VMC-051b: item text, books as stored, written, signed, resolved and copied.
    ('books', [
        ('java', 'BookOracle', 'cases', '@books.json'),
        ('check', 'check_books.exs', '@books.json'),
    ]),
    # VMC-054b: dialogs written as data.
    ('dialogs', [
        ('java', 'DialogOracle', 'cases', '@dialogs.json'),
        ('check', 'check_dialogs.exs', '@dialogs.json'),
    ]),
    # VMC-005d: the item each state gives, and block items with data placed,
    # picked and dropped again.
    ('block_data', [
        ('regen', 'BlockDataOracle', 'facts', '@clone-items.json'),
        ('same', '@clone-items.json', 'priv/registry/clone_items.json'),
        ('java', 'BlockDataOracle', 'cases', '@block-data.json'),
        ('check', 'check_block_data.exs', '@block-data.json'),
    ]),
    # VMC-050a: explosion craters (a TNT minecart's too), exposure and damage over supplied scenes.
    ('explosion', [
        ('regen', 'ExplosionOracle', 'packet', '@explosion-packet.json'),
        ('same', '@explosion-packet.json', 'priv/protocol/explosion_packet.json'),
        ('java', 'ExplosionOracle', '@explosion.json'),
        ('check', 'check_explosion.exs', '@explosion.json'),
    ]),
    # VMC-040a: bed rules and stand-up facts; stand-ups, respawn points, sleep
    # checks and counts, and the sleep packets over probe scenes.
    ('sleep', [
        ('regen', 'SleepOracle', 'facts', '@sleep-facts.json'),
        ('same', '@sleep-facts.json', 'priv/physics/sleep.json'),
        ('java', 'SleepOracle', 'fixtures', '@sleep-fixtures.json'),
        ('check', 'check_sleep.exs', '@sleep-fixtures.json'),
    ]),
    # VMC-097k: items, orbs, primed TNT and falling blocks in every kind of block.
    ('loose_bodies', [
        ('java', 'LooseBodiesOracle', '@loose-bodies.json'),
        ('check', 'check_loose_bodies.exs', '@loose-bodies.json'),
    ]),
    # VMC-046a1: a boat's and a raft's tick, in water, on land and among others.
    ('boats', [
        ('java', 'BoatOracle', '@boats.json'),
        ('check', 'check_boats.exs', '@boats.json'),
    ]),
    # VMC-051c1: paintings and item frames: boxes, walls, saves, hits and uses.
    ('hangings', [
        ('regen', 'HangingOracle', 'facts', '@hanging-facts.json'),
        ('same', '@hanging-facts.json', 'priv/registry/hanging_facts.json'),
        ('java', 'HangingOracle', 'cases', '@hangings.json'),
        ('check', 'check_hangings.exs', '@hangings.json'),
    ]),
    # VMC-034r: cushions: where a click lays one, floors, saves, hits, items, seats.
    ('cushions', [
        ('java', 'CushionOracle', 'cases', '@cushions.json'),
        ('check', 'check_cushions.exs', '@cushions.json'),
    ]),
    # VMC-034t: brushes: when a use brushes, and suspicious blocks brushed and left alone.
    ('brushing', [
        ('regen', 'BrushOracle', 'facts', '@brushing-facts.json'),
        ('same', '@brushing-facts.json', 'priv/physics/brushing.json'),
        ('java', 'BrushOracle', 'cases', '@brushing.json'),
        ('check', 'check_brushing.exs', '@brushing.json'),
    ]),
    # VMC-051c2: armour stands: their data, boxes, hits, clicks and turns.
    ('armor_stands', [
        ('java', 'ArmorStandOracle', 'cases', '@armor-stands.json'),
        ('check', 'check_armor_stands.exs', '@armor-stands.json'),
    ]),
    # VMC-053r6: mannequins: their data, profiles, boxes and hits.
    ('mannequins', [
        ('java', 'MannequinOracle', 'cases', '@mannequins.json'),
        ('check', 'check_mannequins.exs', '@mannequins.json'),
    ]),
    # VMC-051c3: displays, interactions and markers: their data, packets and boxes.
    ('displays', [
        ('java', 'DisplayOracle', 'cases', '@displays.json'),
        ('check', 'check_displays.exs', '@displays.json'),
    ]),
    # VMC-046b2: minecarts tick for tick on rails, slopes and open ground; hopper and TNT ones (VMC-046b3).
    ('minecarts', [
        ('java', 'MinecartOracle', '@minecarts.json'),
        ('check', 'check_minecarts.exs', '@minecarts.json'),
    ]),
    # VMC-051d1: a map drawn step by step over a vanilla world, and its marks;
    # VMC-051d4: the outline of land and water on an explorer map.
    ('maps', [
        ('java', 'ChunkOracle', 'generate', '@world', '@chunks.json'),
        ('regen', 'MapOracle', 'facts', '@map-facts.json'),
        ('same', '@map-facts.json', 'priv/registry/map_facts.json'),
        ('java', 'MapOracle', 'draw', '@chunks.json', '@draw.json'),
        ('check', 'check_map_draw.exs', '@chunks.json', '@draw.json'),
        ('java', 'MapOracle', 'marks', '@marks.json'),
        ('check', 'check_map_marks.exs', '@marks.json'),
        ('java', 'MapOracle', 'outline', '@outline.json'),
        ('check', 'check_map_outline.exs', '@outline.json'),
    ]),
    # VMC-046a2: a boat's seats, where riders get off and what a driver may do.
    ('vehicles', [
        ('java', 'VehicleOracle', '@vehicles.json'),
        ('check', 'check_vehicles.exs', '@vehicles.json'),
    ]),
    # VMC-050a2: falling blocks' motion, landing and drops, and which cells they fall into.
    ('falling_block', [
        ('java', 'FallingBlockOracle', '@falling-block.json'),
        ('check', 'check_falling_block.exs', '@falling-block.json'),
    ]),
    ('container_drop', [
        ('java', 'ContainerDropOracle', '@container-drop.json'),
        ('check', 'check_container_drop.exs', '@container-drop.json'),
    ]),
    ('loot', [
        ('regen', 'LootOracle', 'facts', '@loot-tables.json', '@loot-registries.json', '@loot-blocks.json'),
        ('same', '@loot-tables.json', 'priv/loot/tables.json'),
        ('same', '@loot-registries.json', 'priv/loot/registries.json'),
        ('same', '@loot-blocks.json', 'priv/loot/blocks.json'),
        ('java', 'LootOracle', 'cases', '@loot-cases.json'),
        ('check', 'check_loot.exs', '@loot-cases.json'),
    ]),
    # VMC-034u: trials tick by tick, from the same random.
    ('trial_spawners', [
        ('regen', 'TrialSpawnerOracle', 'facts', '@trial-facts.json'),
        ('same', '@trial-facts.json', 'priv/registry/trial_spawners.json'),
        ('java', 'TrialSpawnerOracle', 'cases', '@trial-cases.json'),
        ('check', 'check_trial_spawners.exs', '@trial-cases.json'),
    ]),
    # VMC-034v: vaults tick by tick and use by use, from the same random.
    ('vaults', [
        ('regen', 'VaultOracle', 'facts', '@vault-facts.json'),
        ('same', '@vault-facts.json', 'priv/registry/vaults.json'),
        ('java', 'VaultOracle', 'cases', '@vault-cases.json'),
        ('check', 'check_vaults.exs', '@vault-cases.json'),
    ]),
    # VMC-016b2: what spectators' uses open, whose eyes a click takes, who is shown to whom.
    ('spectators', [
        ('java', 'SpectatorOracle', 'cases', '@spectators.json'),
        ('check', 'check_spectators.exs', '@spectators.json'),
    ]),
    # VMC-097g: what each player's locator bar is sent as two or three move and change.
    ('waypoints', [
        ('java', 'WaypointOracle', 'cases', '@waypoints.json'),
        ('check', 'check_waypoints.exs', '@waypoints.json'),
    ]),
    # VMC-029e: every block state's drops over tools, breakers, explosions and neighbours.
    ('block_loot', [
        ('java', 'LootOracle', 'blocks', '@block-loot-cases.json'),
        ('check', 'check_block_loot.exs', '@block-loot-cases.json'),
    ]),
    ('cooking_fuel', [
        ('java', 'CookingFuelOracle', '@cooking-fuel.json', '@cooking-fuel-facts.json'),
        ('same', '@cooking-fuel-facts.json', 'priv/physics/cooking_fuel.json'),
        ('check', 'check_cooking_fuel.exs', '@cooking-fuel.json'),
    ]),
    ('cooking_items', [
        ('java', 'CookingItemsOracle', '@cooking-items.json'),
        ('check', 'check_cooking_items.exs', '@cooking-items.json'),
    ]),
    ('cooking_recipes', [
        ('java', 'CookingRecipesOracle', '@cooking-recipes.json'),
        ('check', 'check_cooking_recipes.exs', '@cooking-recipes.json'),
    ]),
    ('cooking_tick', [
        ('java', 'CookingTickOracle', '@cooking-tick.json'),
        ('check', 'check_cooking_tick.exs', '@cooking-tick.json'),
        ('check', 'check_cooking_batch.exs', '@cooking-tick.json'),
    ]),
    ('cooking_placement', [
        ('java', 'CookingPlacementOracle', '@cooking-placement.json'),
        ('check', 'check_cooking_blocks.exs', '@cooking-placement.json'),
    ]),
    ('cooking_menu', [
        ('java', 'CookingMenuOracle', '@cooking-menu.json'),
        ('check', 'check_cooking_menu.exs', '@cooking-menu.json'),
    ]),
    ('cooking_click', [
        ('java', 'CookingClickOracle', '@cooking-click.json'),
        ('check', 'check_cooking_click.exs', '@cooking-click.json'),
    ]),
    ('cooking_slot_edit', [
        ('java', 'CookingSlotEditOracle', '@cooking-slot-edit.json'),
        ('check', 'check_cooking_slot_edit.exs', '@cooking-slot-edit.json'),
    ]),
    ('cooking_opening', [
        ('java', 'CookingOpeningOracle', '@cooking-opening.json'),
        ('check', 'check_cooking_opening.exs', '@cooking-opening.json'),
    ]),
    ('resistance', [
        ('java', 'ResistanceOracle', '@resistance.json'),
        ('check', 'check_resistance.exs', '@resistance.json'),
    ]),
    ('movement_effect', [
        ('java', 'MovementEffectOracle', '@movement-effects.json'),
        ('check', 'check_movement_effects.exs', '@movement-effects.json'),
    ]),
    ('hunger_effect', [
        ('java', 'HungerEffectOracle', '@hunger-effect.json', '@hunger-timing.json'),
        ('check', 'check_hunger_effect.exs', '@hunger-effect.json', '@hunger-timing.json'),
    ]),
    ('hunger_food', [
        ('java', 'HungerFoodOracle', '@hunger-food.json'),
        ('check', 'check_hunger_food.exs', '@hunger-food.json'),
    ]),
    ('instant_drink', [
        ('java', 'InstantDrinkOracle', '@instant-drinks.json'),
        ('check', 'check_instant_drinks.exs', '@instant-drinks.json'),
    ]),
    ('saturation_drink', [
        ('java', 'SaturationDrinkOracle', '@saturation-drinks.json'),
        ('check', 'check_saturation_drinks.exs', '@saturation-drinks.json'),
    ]),
    ('absorption', [
        ('java', 'AbsorptionOracle', '@absorption.json'),
        ('check', 'check_absorption.exs', '@absorption.json'),
    ]),
    ('absorption_damage', [
        ('java', 'AbsorptionDamageOracle', '@absorption-damage.json'),
        ('check', 'check_absorption_damage.exs', '@absorption-damage.json'),
    ]),
    ('healing', [
        ('java', 'HealingOracle', '@healing.json'),
        ('check', 'check_healing.exs', '@healing.json'),
    ]),
    ('instant_healing_state', [
        ('java', 'InstantHealingStateOracle', '@instant-healing-state.json'),
        ('check', 'check_instant_healing_state.exs', '@instant-healing-state.json'),
    ]),
    ('self_magic', [
        ('java', 'SelfMagicOracle', '@self-magic.json'),
        ('check', 'check_self_magic.exs', '@self-magic.json', '@self-magic-elixir.json'),
        ('java', 'SelfMagicOracle', 'verify', '@self-magic-elixir.json'),
    ]),
    ('item_hover', [
        ('java', 'ItemHoverOracle', '@item-hover.json'),
        ('check', 'check_item_hover.exs', '@item-hover.json', '@item-hover-elixir.json'),
        ('java', 'ItemHoverOracle', 'verify', '@item-hover-elixir.json'),
    ]),
    ('block_batch', [
        ('check', 'check_block_batch.exs', '@block-batches.json'),
        ('java', 'BlockBatchOracle', '@block-batches.json'),
    ]),
    ('player_input', [
        ('java', 'PlayerInputOracle', '@player-input.json'),
        ('check', 'check_player_input.exs', '@player-input.json'),
    ]),
    ('player_pose', [
        ('java', 'PlayerPoseOracle', '@player-poses.json'),
        ('check', 'check_player_pose.exs', '@player-poses.json'),
    ]),
    ('entity_collision', [
        ('java', 'EntityCollisionOracle', '@entity-collisions.json'),
        ('check', 'check_entity_collisions.exs', '@entity-collisions.json'),
    ]),
    ('border_collision', [
        ('java', 'BorderCollisionOracle', '@border-collisions.json'),
        ('check', 'check_border_collisions.exs', '@border-collisions.json'),
    ]),
    # Worlds over terrain: vanilla decorates in whatever order its chunk threads
    # reach, so a decorated spawn column can differ between vanilla runs.
    ('spawn', [
        ('java', 'SpawnOracle', 'origins', '@origins.json'),
        ('check', 'check_spawn.exs', 'origins', '@origins.json'),
        ('java', 'SpawnOracle', 'worlds', '@worlds.json', 'terrain'),
        ('check', 'check_spawn.exs', 'worlds', '@worlds.json', 'terrain'),
    ]),
    ('world_border', [
        ('java', 'WorldBorderOracle', 'kernel', '@border-kernel.json'),
        ('check', 'check_world_border.exs', 'kernel', '@border-kernel.json'),
        ('java', 'WorldBorderOracle', 'commands', '@border-commands.json'),
        ('check', 'check_world_border.exs', 'commands', '@border-commands.json'),
    ]),
    ('statistics', [
        ('java', 'StatisticsOracle', '@statistics.json'),
        ('check', 'check_statistics.exs', '@statistics.json'),
    ]),
    # VMC-052c: progress, packets, files, `/advancement` and every trigger's conditions.
    ('advancements', [
        ('regen', 'AdvancementsOracle', 'facts', '@advancement-facts.json'),
        ('same', '@advancement-facts.json', 'priv/advancements/advancements.json'),
        ('java', 'AdvancementsPlayOracle', '@advancements.json'),
        ('check', 'check_advancements.exs', '@advancements.json'),
    ]),
    ('scoreboard', [
        ('java', 'ScoreboardOracle', '@scoreboard.json'),
        ('check', 'check_scoreboard.exs', '@scoreboard.json'),
    ]),
    ('player_fit', [
        ('java', 'PlayerFitOracle', '@pose-fit.json'),
        ('check', 'check_pose_fit.exs', '@pose-fit.json'),
    ]),
    ('collision_shapes', [
        ('java', 'CollisionOracle', '@collisions.json'),
        ('check', 'check_collisions.exs', '@collisions.json'),
        ('java', 'PositionCollisionOracle', '@position-collisions.json'),
        ('check', 'check_position_collisions.exs', '@position-collisions.json'),
        ('java', 'ScaffoldingCollisionOracle', '@scaffolding-collisions.json'),
        ('check', 'check_scaffolding_collisions.exs', '@scaffolding-collisions.json'),
        ('java', 'ShulkerCollisionOracle', '@shulker-collisions.json'),
        ('check', 'check_shulker_collisions.exs', '@shulker-collisions.json'),
        ('java', 'PistonCollisionOracle', '@piston-collisions.json'),
        ('check', 'check_piston_collisions.exs', '@piston-collisions.json'),
    ]),
    ('powder_snow_collision', [
        ('java', 'PowderSnowCollisionOracle', '@powder-snow-collisions.json'),
        ('check', 'check_powder_snow_collisions.exs', '@powder-snow-collisions.json'),
    ]),
    ('movement_collision', [
        ('java', 'MovementCollisionOracle', '@movement-collisions.json'),
        ('check', 'check_movement_collisions.exs', '@movement-collisions.json'),
    ]),
    ('server_movement', [
        ('java', 'ServerMovementOracle', '@server-movement-cases.json'),
        ('check', 'check_server_movement.exs', '@server-movement-cases.json'),
    ]),
    # VMC-042d: a player's steps and strokes, as those around it hear them.
    ('player_steps', [
        ('java', 'PlayerStepOracle', '@player-steps.json'),
        ('check', 'check_player_steps.exs', '@player-steps.json'),
    ]),
    ('step_movement', [
        ('java', 'StepMovementOracle', '@step-movements.json'),
        ('check', 'check_step_movement.exs', '@step-movements.json'),
    ]),
    ('block_scan', [
        ('java', 'BlockScanOracle', '@block-scans.json'),
        ('check', 'check_block_scans.exs', '@block-scans.json'),
    ]),
    ('voxel_intersection', [
        ('java', 'VoxelIntersectionOracle', '@voxel-intersections.json'),
        ('check', 'check_voxel_intersections.exs', '@voxel-intersections.json'),
    ]),
    ('block_collision', [
        ('java', 'BlockCollisionOracle', '@block-collisions.json'),
        ('check', 'check_block_collisions.exs', '@block-collisions.json'),
    ]),
    ('chunk_height', [
        ('java', 'ChunkHeightOracle', '@chunk-heights.json'),
        ('check', 'check_chunk_heights.exs', '@chunk-heights.json'),
    ]),
    ('attribute_metadata', [
        ('regen', 'AttributeMetadata', '@attributes.json'),
        ('same', '@attributes.json', 'priv/protocol/attributes.json'),
    ]),
    ('effect_removal', [
        ('java', 'HostileOracle', 'removal', '@effect-removal.json'),
        ('check', 'check_effect_removal.exs', '@effect-removal.json'),
    ]),
    ('mob_effects', [
        ('java', 'HostileOracle', 'effects', '@mob-effects.json'),
        ('check', 'check_mob_effects.exs', '@mob-effects.json'),
    ]),
    ('potion_colors', [
        ('java', 'BrewingOracle', 'colors', '@potion-colors.json'),
        ('check', 'check_potion_colors.exs', '@potion-colors.json'),
    ]),
    ('brewing_click', [
        ('java', 'BrewingClickOracle', '@brewing-click.json'),
        ('check', 'check_brewing_click.exs', '@brewing-click.json'),
    ]),
    ('brewing_tick', [
        ('java', 'BrewingOracle', 'tick', '@brewing-ticks.json'),
        ('check', 'check_brewing_tick.exs', '@brewing-ticks.json'),
    ]),
    # VMC-032c6e: crafters' crafts, toggles, hopper inserts and menu clicks.
    ('crafter_craft', [
        ('java', 'CrafterOracle', 'craft', '@crafter-craft.json'),
        ('check', 'check_crafter_craft.exs', '@crafter-craft.json'),
    ]),
    ('crafter_click', [
        ('java', 'CrafterOracle', 'clicks', '@crafter-clicks.json'),
        ('check', 'check_crafter_click.exs', '@crafter-clicks.json'),
    ]),
    ('campfire_tick', [
        ('java', 'CampfireOracle', '@campfire-ticks.json'),
        ('check', 'check_campfire_tick.exs', '@campfire-ticks.json'),
    ]),
    ('brewing_facts', [
        ('regen', 'BrewingOracle', 'facts', '@brewing.json'),
        ('same', '@brewing.json', 'priv/crafting/brewing.json'),
    ]),
    ('effect_metadata', [
        ('regen', 'EffectMetadata', '@effect-facts.json'),
        ('same', '@effect-facts.json', 'priv/protocol/effect_facts.json'),
    ]),
    ('interaction_range', [
        ('java', 'InteractionRangeOracle', '@ranges.json'),
        ('check', 'check_interaction_ranges.exs', '@ranges.json', '@ranges-elixir.json'),
        ('java', 'InteractionRangeOracle', 'verify', '@ranges-elixir.json'),
    ]),
    ('game_mode', [
        ('java', 'GameModeOracle', '@modes.json'),
        ('check', 'check_game_modes.exs', '@modes.json', '@modes-elixir.json'),
        ('java', 'GameModeOracle', 'verify', '@modes-elixir.json'),
    ]),
    ('abilities', [
        ('java', 'AbilitiesOracle', '@abilities.json'),
        ('check', 'check_abilities.exs', '@abilities.json'),
    ]),
    ('discovery', [
        ('java', 'DiscoveryOracle', '@discovery.jsonl'),
        ('check', 'check_discovery.exs', '@discovery.jsonl'),
    ]),
    # VMC-009: keys, chains, what each client saw, and the packets of every message.
    ('signed_chat', [
        ('java', 'SignedChatOracle', '@signed-chat.json'),
        ('check', 'check_signed_chat.exs', '@signed-chat.json'),
    ]),
    # VMC-010h: `server.properties`, the server list and the query protocol.
    ('server_settings', [
        ('java', 'ServerSettingsOracle', '@server-settings.json'),
        ('check', 'check_server_settings.exs', '@server-settings.json'),
    ]),
    ('auth_profile', [
        ('java', 'AuthProfileOracle', '@auth-profiles.jsonl'),
        ('check', 'check_auth.exs', '@auth-profiles.jsonl', '@auth-elixir.jsonl'),
        ('java', 'AuthProfileOracle', 'verify', '@auth-elixir.jsonl'),
    ]),
    ('item_food', [
        ('java', 'ItemFoodOracle', 'generate', '@food-items.json', '@food-components.json'),
        ('same', '@food-items.json', 'priv/protocol/food_items.json'),
        ('check', 'check_item_food.exs', '@food-items.json', '@food-components.json', '@food-encoded.json'),
        ('java', 'ItemFoodOracle', 'verify', '@food-encoded.json'),
    ]),
    ('potion', [
        ('java', 'PotionOracle', '@potions.json', '@potion-cases.json'),
        ('same', '@potions.json', 'priv/protocol/potions.json'),
        ('check', 'check_potions.exs', '@potions.json', '@potion-cases.json', '@potion-encoded.json'),
        ('java', 'PotionOracle', 'verify', '@potion-encoded.json'),
    ]),
    ('item_use', [
        ('java', 'ItemUseOracle', 'generate', '@item-use-cases.json'),
        ('check', 'check_item_use.exs', '@item-use-cases.json', '@item-use-encoded.json'),
        ('java', 'ItemUseOracle', 'verify', '@item-use-encoded.json'),
    ]),
    ('equipment', [
        ('java', 'EquipmentOracle', 'generate', '@equipment-cases.json'),
        ('check', 'check_equipment.exs', '@equipment-cases.json', '@equipment-encoded.json'),
        ('java', 'EquipmentOracle', 'verify', '@equipment-encoded.json'),
    ]),
    ('item_metadata', [
        ('regen', 'ItemMetadata', '@items.json', '@defaults.json', '@component-types.json', '@builtin-registries.json'),
        ('same', '@items.json', 'priv/protocol/items.json'),
        ('same', '@builtin-registries.json', 'priv/protocol/builtin_registries.json'),
        ('same', '@defaults.json', 'priv/protocol/item_defaults.json'),
        ('same', '@component-types.json', 'priv/protocol/component_types.json'),
    ]),
    ('item_components', [
        ('java', 'ItemComponentOracle', 'generate', '@component-cases.json'),
        ('check', 'check_item_components.exs', '@component-cases.json', '@component-elixir.json'),
        ('java', 'ItemComponentOracle', 'verify', '@component-elixir.json'),
    ]),
    ('stack_identity', [
        ('java', 'StackIdentityOracle', '@identity.json'),
        ('check', 'check_stack_identity.exs', '@identity.json'),
    ]),
    ('text', [
        ('java', 'TextOracle', '@text.json'),
        ('check', 'check_text.exs', '@text.json', '@elixir-text.json'),
        ('java', 'TextOracle', 'verify', '@elixir-text.json'),
    ]),
    ('enchantment', [
        ('java', 'EnchantmentOracle', '@enchantments.json'),
        ('check', 'check_enchantments.exs', '@enchantments.json', '@elixir-enchantments.json'),
        ('java', 'EnchantmentOracle', 'verify', '@elixir-enchantments.json'),
    ]),
    # VMC-037q: the enchantment engine's hooks against vanilla's `EnchantmentHelper`.
    ('enchantment_effects', [
        ('java', 'EnchantmentEffectOracle', '@enchantment-effects.json'),
        ('check', 'check_enchantment_effects.exs', '@enchantment-effects.json'),
    ]),
    # VMC-038a: the enchanting table's bookshelves, offers and enchanting.
    ('enchanting_table', [
        ('java', 'EnchantingTableOracle', '@enchanting-table.json'),
        ('check', 'check_enchanting_table.exs', '@enchanting-table.json'),
    ]),
    # VMC-038b: the anvil's and grindstone's results, costs and experience.
    ('anvil', [
        ('java', 'AnvilOracle', '@anvil.json'),
        ('check', 'check_anvil.exs', '@anvil.json'),
    ]),
    # VMC-038c: what a smithing table makes of its inputs.
    ('smithing', [
        ('java', 'SmithingOracle', '@smithing-cases.json'),
        ('check', 'check_smithing.exs', '@smithing-cases.json'),
    ]),
    ('tooltip', [
        ('java', 'TooltipOracle', '@tooltips.json'),
        ('check', 'check_tooltips.exs', '@tooltips.json', '@elixir-tooltips.json'),
        ('java', 'TooltipOracle', 'verify', '@elixir-tooltips.json'),
    ]),
    ('clock', [
        ('java', 'ClockOracle', '@clocks.json'),
        ('check', 'check_clocks.exs', '@clocks.json', '@elixir-clocks.json'),
        ('java', 'ClockOracle', 'verify', '@elixir-clocks.json'),
    ]),
    ('weather', [
        ('java', 'WeatherOracle', '@weather.json'),
        ('check', 'check_weather.exs', '@weather.json'),
    ]),
    ('difficulty', [
        ('java', 'DifficultyOracle', '@difficulty.json'),
        ('check', 'check_difficulty.exs', '@difficulty.json'),
    ]),
    ('encryption', [
        ('check', 'check_encryption.exs', 'generate', '@encryption.json'),
        ('java', 'EncryptionOracle', '@encryption.json'),
        ('check', 'check_encryption.exs', 'verify', '@encryption.json'),
    ]),
    ('inventory_behavior', [
        ('regen', 'InventoryBehaviorOracle'),
    ]),
    ('crafting_table_access', [
        ('java', 'CraftingTableAccessOracle', '@table-access.json'),
        ('check', 'check_table_access.exs', '@table-access.json'),
    ]),
    ('table_menu', [
        ('java', 'TableMenuOracle', '@table-menu.json'),
        ('check', 'check_table_menu.exs', '@table-menu.json'),
    ]),
    # VMC-076d: facts, cases, menus and drops from one oracle run.
    ('player_crafting', [
        ('java', 'PlayerCraftingOracle', '@player-crafting-menu.json', '@player-crafting-drops.json'),
        ('check', 'check_player_crafting_menu.exs', '@player-crafting-menu.json'),
        ('check', 'check_player_crafting_gestures.exs', '@player-crafting-drops.json'),
    ]),
    ('table_menu_click', [
        ('java', 'TableMenuClickOracle', '@table-clicks.json'),
        ('check', 'check_table_clicks.exs', '@table-clicks.json', '@table-packets.json'),
        ('java', 'TableMenuClickOracle', 'verify', '@table-packets.json'),
    ]),
    ('crafting_bulk', [
        ('java', 'CraftingBulkOracle', '@crafting-bulk.json'),
        ('check', 'check_crafting_bulk.exs', '@crafting-bulk.json'),
    ]),
    ('remainder_crafting', [
        ('java', 'RemainderCraftingOracle', '@crafting-remainders.json'),
        ('check', 'check_crafting_remainders.exs', '@crafting-remainders.json'),
    ]),
    ('item', [
        ('java', 'ItemOracle', 'generate', '@item-fixtures.json'),
        ('check', 'check_items.exs', '@item-fixtures.json', '@elixir-items.json'),
        ('java', 'ItemOracle', 'verify', '@elixir-items.json'),
    ]),
    ('entity', [
        ('java', 'EntityOracle', 'generate', '@entity-fixtures.json'),
        ('check', 'check_entities.exs', '@entity-fixtures.json', '@elixir-entities.json'),
        ('java', 'EntityOracle', 'verify', '@elixir-entities.json'),
    ]),
    # VMC-015i: whole vanilla zombie ticks over block scenes against the kernel's mob tick.
    ('spawn_facts', [
        ('regen', 'NaturalSpawnOracle', 'facts', '@spawn-facts.json'),
        ('same', '@spawn-facts.json', 'priv/registry/spawn_facts.json'),
    ]),
    ('natural_spawning', [
        ('java', 'NaturalSpawnOracle', 'fixtures', '@natural-spawning.json'),
        ('check', 'check_natural_spawning.exs', '@natural-spawning.json'),
    ]),
    # VMC-044d6: the patrol spawner's draws and pillagers.
    ('patrols', [
        ('java', 'PatrolOracle', 'fixtures', '@patrols.json'),
        ('check', 'check_patrols.exs', '@patrols.json'),
    ]),
    # VMC-044e2: Bad Omen and Raid Omen on players, and the raids they start.
    ('omens', [
        ('java', 'OmenOracle', 'fixtures', '@omens.json'),
        ('check', 'check_omens.exs', '@omens.json'),
    ]),
    ('aquatic_packs', [
        ('java', 'AquaticPackOracle', '@aquatic-packs.json'),
        ('check', 'check_aquatic_packs.exs', '@aquatic-packs.json'),
    ]),
    ('water_age', [
        ('java', 'WaterAgeOracle', '@water-age.json'),
        ('check', 'check_water_age.exs', '@water-age.json'),
    ]),
    ('turtle_egg_place', [
        ('java', 'TurtleEggPlaceOracle', '@turtle-egg-place.json'),
        ('check', 'check_turtle_egg_place.exs', '@turtle-egg-place.json'),
    ]),
    ('puffer_touch', [
        ('java', 'PufferTouchOracle', '@puffer-touch.json'),
        ('check', 'check_puffer_touch.exs', '@puffer-touch.json'),
    ]),
    ('puffer_resize', [
        ('java', 'PufferResizeOracle', '@puffer-resize.json'),
        ('check', 'check_puffer_resize.exs', '@puffer-resize.json'),
    ]),
    ('dolphin_treasure', [
        ('java', 'DolphinTreasureOracle', '@dolphin-treasure.json'),
        ('check', 'check_mob_ai.exs', '@dolphin-treasure.json', '6'),
    ]),
    ('dolphin_breath', [
        ('java', 'DolphinBreathOracle', '@dolphin-breath.json'),
        ('check', 'check_dolphin_breath.exs', '@dolphin-breath.json'),
    ]),
    ('turtle_growth', [
        ('java', 'TurtleGrowthOracle', '@turtle-growth.json'),
        ('check', 'check_turtle_growth.exs', '@turtle-growth.json'),
    ]),
    ('piston_player', [
        ('java', 'PistonPlayerOracle', '@piston-player.json'),
        ('check', 'check_piston_player.exs', '@piston-player.json'),
    ]),
    ('attack_speed', [
        ('java', 'AttackSpeedOracle', '@attack-speed.json'),
        ('check', 'check_attack_speed.exs', '@attack-speed.json'),
    ]),
    ('shulker_bullet_hurt', [
        ('java', 'ShulkerBulletHurtOracle', '@shulker-bullet-hurt.json'),
        ('check', 'check_shulker_bullet_hurt.exs', '@shulker-bullet-hurt.json'),
    ]),
    ('endermite_life', [
        ('java', 'EndermiteLifeOracle', '@endermite-life.json'),
        ('check', 'check_endermite_life.exs', '@endermite-life.json'),
    ]),
    ('shulker_push', [
        ('java', 'ShulkerPushOracle', '@shulker-push.json'),
        ('check', 'check_shulker_push.exs', '@shulker-push.json'),
    ]),
    ('shulker_mob_collision', [
        ('java', 'ShulkerMobCollisionOracle', '@shulker-mob-collision.json'),
        ('check', 'check_shulker_mob_collision.exs', '@shulker-mob-collision.json'),
    ]),
    ('shulker_player_collision', [
        ('java', 'ShulkerPlayerCollisionOracle', '@shulker-player-collision.json'),
        ('check', 'check_shulker_player_collision.exs', '@shulker-player-collision.json'),
    ]),
    ('shulker_body_box', [
        ('java', 'ShulkerBodyBoxOracle', '@shulker-body-box.json'),
        ('check', 'check_shulker_body_box.exs', '@shulker-body-box.json'),
    ]),
    ('guardian_hurt', [
        ('java', 'GuardianHurtOracle', '@guardian-hurt.json'),
        ('check', 'check_guardian_hurt.exs', '@guardian-hurt.json'),
    ]),
    ('mob_travel', [
        ('java', 'MobTravelOracle', '@mob-travel.json'),
        ('check', 'check_mob_travel.exs', '@mob-travel.json'),
    ]),
    # VMC-034q: a fishing hook's cast, flight, waits, bites and reel, bit for bit.
    ('fishing', [
        ('java', 'FishingOracle', '@fishing.json'),
        ('check', 'check_fishing.exs', '@fishing.json'),
    ]),
    # VMC-037o: arrows, thrown items, fireballs and eyes of ender through the projectile kernel.
    ('projectiles', [
        ('java', 'ProjectileOracle', '@projectiles.json'),
        ('check', 'check_projectiles.exs', '@projectiles.json'),
    ]),
    # VMC-041a: what the AI reads of vanilla, and whole mobs with their goals.
    ('ai_facts', [
        ('regen', 'MobAiOracle', 'facts', '@ai-facts.json'),
        ('same', '@ai-facts.json', 'priv/registry/ai_facts.json'),
    ]),
    ('mob_ai', [
        ('java', 'MobAiOracle', 'cases', '@mob-ai.json'),
        ('check', 'check_mob_ai.exs', '@mob-ai.json'),
    ]),
    # VMC-030: everything vanilla has, each with a status in `scripts/checklist.json`.
    ('checklist', [
        ('java', 'ChecklistOracle', '@checklist.json'),
        ('check', 'check_checklist.exs', '@checklist.json'),
    ]),
    # VMC-043n: what each living type registers after its constructor.
    ('mob_list', [
        ('java', 'MobListOracle', '@mob-list.json'),
        ('check', 'check_mob_list.exs', '@mob-list.json'),
    ]),
    # VMC-043d: the Nether's mobs with their goals and brains.
    ('nether_mobs', [
        ('java', 'NetherMobOracle', 'cases', '@nether-mobs.json'),
        ('check', 'check_mob_ai.exs', '@nether-mobs.json', '31'),
    ]),
    # VMC-043n: piglins with crossbows, hunting, looting and at a door; VMC-043n1: brutes,
    # zoglins, hoglins in love, and what turns outside the Nether.
    ('piglins', [
        ('java', 'PiglinOracle', 'cases', '@piglins.json'),
        ('check', 'check_mob_ai.exs', '@piglins.json', '20'),
    ]),
    # VMC-043k: animals with brains (armadillos, goats, frogs, tadpoles).
    ('brain_animals', [
        ('java', 'BrainAnimalOracle', 'cases', '@brain-animals.json'),
        ('check', 'check_mob_ai.exs', '@brain-animals.json', '87'),
    ]),
    # VMC-045c: the warden.
    ('warden', [
        ('java', 'WardenOracle', 'cases', '@warden.json'),
        ('check', 'check_mob_ai.exs', '@warden.json', '12'),
    ]),
    # VMC-043l1: sniffers.
    ('sniffer', [
        ('java', 'SnifferOracle', 'cases', '@sniffer.json'),
        ('check', 'check_mob_ai.exs', '@sniffer.json', '13'),
    ]),
    # VMC-043m5: breezes.
    ('breeze', [
        ('java', 'BreezeOracle', 'cases', '@breeze.json'),
        ('check', 'check_mob_ai.exs', '@breeze.json', '19'),
    ]),
    # Mobs freezing in powder snow.
    ('frost', [
        ('java', 'FrostOracle', 'cases', '@frost.json'),
        ('check', 'check_mob_ai.exs', '@frost.json', '14'),
    ]),
    # VMC-043m4: creakings.
    ('creaking', [
        ('java', 'CreakingOracle', 'cases', '@creaking.json'),
        ('check', 'check_mob_ai.exs', '@creaking.json', '26'),
    ]),
    # VMC-043l2: allays.
    ('allay', [
        ('java', 'AllayOracle', 'cases', '@allay.json'),
        ('check', 'check_mob_ai.exs', '@allay.json', '15'),
    ]),
    # VMC-043j1: bees.
    ('bee', [
        ('java', 'BeeOracle', 'cases', '@bee.json'),
        ('check', 'check_mob_ai.exs', '@bee.json', '28'),
    ]),
    # VMC-045b2a: withers.
    ('wither', [
        ('java', 'WitherOracle', 'cases', '@wither.json'),
        ('check', 'check_mob_ai.exs', '@wither.json', '17'),
    ]),
    # VMC-043m6: sulfur cubes.
    ('sulfur_cube', [
        ('java', 'SulfurCubeOracle', 'cases', '@sulfur-cube.json'),
        ('check', 'check_mob_ai.exs', '@sulfur-cube.json', '69'),
    ]),
    # VMC-044d: illagers and raiders with their goals and patrols; the
    # evoker's spells, its vexes and fangs.
    ('illagers', [
        ('java', 'IllagerOracle', 'cases', '@illagers.json'),
        ('check', 'check_mob_ai.exs', '@illagers.json', '28'),
        ('java', 'IllagerOracle', 'fangs', '@evoker-fangs.json'),
        ('check', 'check_evoker_fangs.exs', '@evoker-fangs.json'),
    ]),
    # VMC-043n3: illusioners, zombies through a village, dolphins after a
    # boat, a creeper's fall and what a push leaves on a mob without AI.
    ('habits', [
        ('java', 'HabitOracle', 'cases', '@habits.json'),
        ('check', 'check_mob_ai.exs', '@habits.json', '9'),
    ]),
    # VMC-044e1: raids (waves by difficulty, the bonus wave, a loss, a moved
    # centre, failed spawns, the timeout, peaceful and the rule) with their
    # bar, horn, spawns and heroes; a bell's resonance and raiders' glow
    # (VMC-044e5); vanilla's codec reading ValiMC's export.
    ('raids', [
        ('java', 'RaidOracle', 'cases', '@raids.json'),
        ('check', 'check_raids.exs', '@raids.json'),
        ('check', 'check_raids.exs', 'export', '@raids-export.dat'),
        ('java', 'RaidOracle', 'codec', '@raids-export.dat'),
    ]),
    # VMC-044d5: ravagers: melee, leaves, a shield's stun and the roar.
    ('ravagers', [
        ('java', 'RavagerOracle', 'cases', '@ravagers.json'),
        ('check', 'check_mob_ai.exs', '@ravagers.json', '4'),
    ]),
    # VMC-043b: what the overworld hostiles read of vanilla, and their finalizeSpawn.
    ('hostile_facts', [
        ('regen', 'HostileOracle', 'facts', '@hostile-facts.json'),
        ('same', '@hostile-facts.json', 'priv/registry/hostile_facts.json'),
    ]),
    ('hostile_spawns', [
        ('java', 'HostileOracle', 'spawns', '@hostile-spawns.json'),
        ('check', 'check_hostile_spawns.exs', '@hostile-spawns.json'),
        # VMC-097j: those a hurt zombie calls on hard.
        ('java', 'ReinforcementOracle', 'fixtures', '@reinforcements.json'),
        ('check', 'check_reinforcements.exs', '@reinforcements.json'),
    ]),
    # VMC-043e: shulker bullets made, steered and turned as vanilla's.
    ('shulker_bullets', [
        ('java', 'ShulkerBulletOracle', '@shulker-bullets.json'),
        ('check', 'check_shulker_bullets.exs', '@shulker-bullets.json'),
    ]),
    ('hostile_ai', [
        ('java', 'HostileOracle', 'cases', '@hostile-ai.json'),
        ('check', 'check_mob_ai.exs', '@hostile-ai.json', '63'),
    ]),
    # VMC-044a: the village's facts (POI types, professions, the schedule) and
    # villagers living a day by their brains over beds, job sites and bells.
    ('village_facts', [
        ('regen', 'VillageOracle', 'facts', '@village-facts.json'),
        ('same', '@village-facts.json', 'priv/registry/village_facts.json'),
    ]),
    # VMC-043n2: what a composter takes, and the chance each item adds a layer.
    ('composter_facts', [
        ('regen', 'ComposterOracle', 'facts', '@composter-facts.json'),
        ('same', '@composter-facts.json', 'priv/registry/composter_facts.json'),
    ]),
    ('village', [
        ('java', 'VillageOracle', 'cases', '@village.json'),
        ('check', 'check_village.exs', '@village.json'),
        # VMC-044e5: which hits ring a bell.
        ('java', 'VillageOracle', 'bells', '@bells.json'),
        ('check', 'check_bells.exs', '@bells.json'),
    ]),
    # VMC-044b1: the trade facts and merchants' offers drawn from shared random sequences.
    ('trades', [
        ('regen', 'TradeOracle', 'facts', '@trade-facts.json'),
        ('same', '@trade-facts.json', 'priv/loot/trades.json'),
        ('java', 'TradeOracle', 'cases', '@trades.json'),
        ('check', 'check_trades.exs', '@trades.json'),
    ]),
    # VMC-044b2: the merchant menu's clicks and selections, and its packets' bytes.
    ('merchant_menu', [
        ('java', 'MerchantMenuOracle', '@merchant-menu.json'),
        ('check', 'check_merchant_menu.exs', '@merchant-menu.json'),
    ]),
    # VMC-041b: single searches of the walk, swim, fly and amphibious evaluators.
    ('paths', [
        ('java', 'MobAiOracle', 'paths', '@paths.json'),
        ('check', 'check_paths.exs', '@paths.json'),
    ]),
    # VMC-043c: farm animals' facts, whole animals ticking, and breedings.
    ('animal_facts', [
        ('regen', 'AnimalOracle', 'facts', '@animal-facts.json'),
        ('same', '@animal-facts.json', 'priv/registry/animal_facts.json'),
        # VMC-043k2: goat horns' instruments.
        ('regen', 'AnimalOracle', 'instruments', '@instruments.json'),
        ('same', '@instruments.json', 'priv/protocol/instruments.json'),
    ]),
    ('animals', [
        ('java', 'AnimalOracle', 'cases', '@animals.json'),
        ('check', 'check_animals.exs', '@animals.json', '40'),
    ]),
    # VMC-046d: mounts that are not horses, with players on them.
    ('mounts', [
        ('java', 'MountOracle', '@mounts.json'),
        ('check', 'check_animals.exs', '@mounts.json', '106'),
    ]),
    # VMC-043n4: leads from mob to mob, a happy ghast's four among them.
    ('mob_leads', [
        ('java', 'LeadOracle', '@mob-leads.json'),
        ('check', 'check_animals.exs', '@mob-leads.json', '24'),
    ]),
    # VMC-043g, VMC-043h: hands and hits on wolves and cats, wolf packs (their
    # ticks are in `animals`).
    ('tame', [
        ('java', 'TameOracle', '@tame.json'),
        ('check', 'check_tame.exs', '@tame.json'),
    ]),
    # VMC-043f: what a spawn egg's components and entity data make of a mob,
    # where it stands, and the baby it makes of one.
    ('spawn_eggs', [
        ('java', 'SpawnEggOracle', 'cases', '@spawn-eggs.json'),
        ('check', 'check_spawn_eggs.exs', '@spawn-eggs.json'),
    ]),
    ('bucket_mobs', [
        ('regen', 'BucketMobOracle', 'facts', '@bucket-facts.json'),
        ('same', '@bucket-facts.json', 'priv/registry/bucket_facts.json'),
        ('java', 'BucketMobOracle', 'cases', '@bucket-mobs.json'),
        ('java', 'BucketMobOracle', 'inventory', '@bucket-inventory.json'),
        ('java', 'BucketMobOracle', 'positions', '@bucket-positions.json'),
        ('java', 'BucketMobOracle', 'spawns', '@bucket-spawns.json'),
        ('check', 'check_bucket_mobs.exs', '@bucket-mobs.json', '@bucket-inventory.json', '@bucket-positions.json', '@bucket-spawns.json'),
    ]),
    ('entity_position', [
        ('java', 'EntityPositionOracle', 'generate', '@entity-position.json'),
        ('check', 'check_entity_position.exs', '@entity-position.json', '@entity-position-elixir.json'),
        ('java', 'EntityPositionOracle', 'verify', '@entity-position-elixir.json'),
    ]),
    ('item_drop', [
        ('java', 'ItemDropOracle', '@item-launch.json'),
        ('check', 'check_item_drop.exs', '@item-launch.json'),
    ]),
    ('item_merge', [
        ('java', 'ItemMergeOracle', '@item-merge.json'),
        ('check', 'check_item_merge.exs', '@item-merge.json'),
    ]),
    ('item_void', [
        ('java', 'ItemVoidOracle', '@item-void.json'),
        ('check', 'check_item_void.exs', '@item-void.json'),
    ]),
    ('item_pickup', [
        ('java', 'ItemPickupOracle', '@item-pickup.json'),
        ('check', 'check_item_pickup.exs', '@item-pickup.json'),
    ]),
    ('item_pickup_contact', [
        ('java', 'ItemPickupContactOracle', '@pickup-contact.json'),
        ('check', 'check_item_pickup_contact.exs', '@pickup-contact.json'),
    ]),
    ('cooking_experience', [
        ('java', 'CookingExperienceOracle', '@cooking-experience.json'),
        ('check', 'check_cooking_experience.exs', '@cooking-experience.json'),
    ]),
    # VMC-033i: every recipe as vanilla writes it, the book's packets and clicks in it.
    ('recipes', [
        ('regen', 'RecipesOracle', '@recipes.json'),
        ('same', '@recipes.json', 'priv/crafting/vanilla_recipes.json'),
    ]),
    # VMC-033j: what every crafting recipe makes of random grids, and clicks on it.
    ('crafting', [
        ('java', 'CraftingOracle', '@crafting-grids.json', '@crafting-clicks.json'),
        ('check', 'check_crafting.exs', '@crafting-grids.json', '@crafting-clicks.json'),
    ]),
    ('recipe_book', [
        ('java', 'RecipeBookOracle', '@recipe-book.json'),
        ('check', 'check_recipe_book.exs', '@recipe-book.json'),
    ]),
    ('recipe_placement', [
        ('java', 'RecipePlacementOracle', '@recipe-placement.json'),
        ('check', 'check_recipe_placement.exs', '@recipe-placement.json'),
    ]),
    ('experience_orb', [
        ('java', 'ExperienceOrbOracle', 'generate', '@experience-orbs.json'),
        ('check', 'check_experience_orbs.exs', '@experience-orbs.json', '@experience-orbs-encoded.json'),
        ('java', 'ExperienceOrbOracle', 'verify', '@experience-orbs-encoded.json'),
    ]),
    ('orb_motion', [
        ('java', 'OrbMotionOracle', '@orb-motion.json'),
        ('check', 'check_orb_motion.exs', '@orb-motion.json'),
    ]),
    ('orbs', [
        ('java', 'OrbOracle', '@orbs.json'),
        ('check', 'check_orbs.exs', '@orbs.json'),
    ]),
    ('item_burn', [
        ('java', 'ItemBurnOracle', '@item-burn.json'),
        ('check', 'check_item_burn.exs', '@item-burn.json'),
    ]),
    ('player_experience', [
        ('java', 'PlayerExperienceOracle', '@player-experience.json'),
        ('check', 'check_player_experience.exs', '@player-experience.json'),
    ]),
]

# VMC-008b1: stages that hold as well where a data pack changed nearly every tag. `TagPack`
# runs the oracle on a jar with the pack's tags for vanilla's, `with_tag_pack.exs` the check
# in a server that loaded the pack: stage `tagged_NAME`.
TAGGED = ('beacons', 'loom', 'springs', 'hand_use', 'lectern', 'shelves', 'explosion', 'combat',
          'fishing', 'boats', 'hoppers', 'enchantment_effects', 'cooking_fuel', 'locks',
          'enchanting_table', 'anvil', 'player_steps', 'sleep', 'loot', 'trades', 'hangings',
          'projectiles', 'rails', 'minecarts', 'wild', 'storms', 'fluids', 'vehicles', 'hives',
          'mob_ai', 'frost', 'falling_block')
TAGGED += ('portals', 'combat_log', 'stonecutter', 'mount_menu', 'fluid_flow', 'fluid_contact',
           'fluid_eye', 'cushions', 'armor_stands', 'loose_bodies', 'maps', 'vaults',
           'trial_spawners', 'spectators', 'advancements', 'smithing', 'player_crafting',
           'table_menu_click', 'crafting_bulk', 'crafting', 'recipe_book', 'recipe_placement',
           'cooking_recipes', 'dragon_actor', 'dragon_damage', 'spears', 'mining_tool',
           'player_mining', 'damage_protection', 'damage_immunity', 'status_damage', 'armor_wear',
           'climb_contact', 'player_air', 'freezing_eligibility', 'landing', 'player_void',
           'redstone', 'fire', 'growth', 'heightmap', 'vibrations', 'resistance', 'mob_effects',
           'natural_spawning', 'nether_mobs', 'piglins', 'warden', 'sniffer', 'breeze', 'creaking',
           'allay', 'bee', 'illagers', 'habits', 'ravagers', 'hostile_spawns', 'hostile_ai',
           'village', 'paths', 'animals', 'mounts', 'mob_leads', 'tame', 'brain_animals',
           'sulfur_cube')
# Not among them, though tags change what vanilla does there (every other stage's scenes came
# out the same under the pack, VMC-008b5):
#   place, locate, worldgen_*  generation has its own way to packs (`mix valimc.worldgen_packs`)
#   support, placement         classes sorted by tag, which `tag_classes` compares
#   mob_travel                 its scenes record hurts without taking them, ours take them
#   growth: trees, features    what the generator grows
#   dispensers, command_scripts  start a server of their own; `tag_facts_dispensers` has the facts
assert set(TAGGED) <= {name for name, _ in STAGES}, set(TAGGED) - {name for name, _ in STAGES}
TAGGED_CHECK = 'with_tag_pack.exs'
GENERATED = {'@growth-trees.json', '@growth-features.json'}


def tagged(steps):
    pack = '@world/datapacks/tags'
    yield 'java', 'TagPack', 'make', pack, '7'
    for kind, target, *args in steps:
        if GENERATED & set(args):
            continue
        if kind == 'java':
            yield kind, 'TagPack', 'run', pack, target, *args
        elif kind == 'check':
            yield kind, TAGGED_CHECK, '@world', target, *args


STAGES += [(f'tagged_{name}', list(tagged(steps))) for name, steps in STAGES if name in TAGGED]


# VMC-008b2: the generated facts vanilla makes out of its tags (`Valimc.Data.TagFacts.files/0`),
# written by their own oracles on a server whose tags are a pack's: stage `tag_facts_NAME`.
TAG_FACTS = {
    'animal_facts': ('protocol/instruments.json', 'registry/animal_facts.json'),
    'ai_facts': ('registry/ai_facts.json',),
    'block_facts': ('registry/block_facts.json',),
    'dispensers': ('physics/dispensers.json',),
    'growth': ('physics/growth.json',),
    'hostile_facts': ('registry/hostile_facts.json',),
    'loot': ('loot/registries.json',),
    'sleep': ('physics/sleep.json',),
    'spawn_facts': ('registry/spawn_facts.json',),
    'trades': ('loot/trades.json',),
    'village_facts': ('registry/village_facts.json',),
}


def tag_facts(name, steps):
    pack = '@world/datapacks/tags'
    outs = {target.removeprefix('priv/'): out for kind, out, target, *_ in steps if kind == 'same'}
    outs = {file: outs[file] for file in TAG_FACTS[name]}
    yield 'java', 'TagPack', 'make', pack, '7'
    for kind, target, *args in steps:
        if kind == 'regen' and any(out in args for out in outs.values()):
            yield 'java', 'TagPack', 'run', pack, target, *args
    yield 'check', 'check_tag_facts.exs', '@world', *(arg for pair in outs.items() for arg in pair)


STAGES += [(f'tag_facts_{name}', list(tag_facts(name, steps))) for name, steps in STAGES
           if name in TAG_FACTS]
STAGES += [('tag_facts_mining_tools', [
    ('java', 'TagPack', 'make', '@world/datapacks/tags', '7'),
    ('java', 'TagPack', 'run', '@world/datapacks/tags', 'MiningToolOracle', '@mining-tools.json',
     '@mining-tool-cases.json'),
    ('check', 'check_tag_facts.exs', '@world', 'physics/mining_tools.json', '@mining-tools.json'),
])]

# VMC-008c1: the registries a client is told of, out of a data pack.
# VMC-008c3: environment attributes, what weather makes of them, timelines and dimension types.
STAGES += [('environment_facts', [
    ('regen', 'EnvironmentOracle', 'facts', '@environment.json'),
    ('same', '@environment.json', 'priv/registry/environment.json'),
    ('regen', 'EnvironmentOracle', 'biomes', '@biome_attributes.json'),
    ('same', '@biome_attributes.json', 'priv/registry/biome_attributes.json'),
])]
STAGES += [('registry_pack', [
    ('java', 'RegistryPack', 'cases', '@cases.json', '11', '400'),
    ('java', 'RegistryPack', 'make', '@world/datapacks/registries', '11'),
    ('java', 'RegistryPack', 'load', '@world/datapacks/registries', '@loaded.json'),
    ('check', 'check_registry_pack.exs', '@cases.json', '@world', '@loaded.json', '@enchantments.json'),
    ('java', 'RegistryPack', 'verify', '@cases.json', '@enchantments.json'),
    ('java', 'EnchantmentEffectOracle', '@effects.json', '@world/datapacks/registries'),
    ('check', 'check_enchantment_effects.exs', '@effects.json', '@world'),
    ('java', 'TransformOracle', '@world/datapacks/registries', '@transforms.json'),
    ('check', 'check_transformers.exs', '@transforms.json', '@world'),
    ('java', 'EnvironmentOracle', 'values', '@world/datapacks/registries', '@attributes.json', '11', '6000'),
    ('check', 'check_attributes.exs', '@attributes.json', '@world'),
])]
