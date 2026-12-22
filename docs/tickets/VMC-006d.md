# VMC-006d — Stored game rules

Status: Awaiting client
Milestone: M4
Depends on: [VMC-085](VMC-085.md) (the first stored rule), [VMC-053](done/VMC-053.md) (`/gamerule`).
Note: The backlog first named this slice VMC-006a, an ID the world clocks already hold.

Every 26.3 game rule is stored with the world, sent where the client reads
it, enforced where its system exists, and `/gamerule` runs them all. The
slice runs in three parts, one commit each.

## VMC-006d1 — the store, `/gamerule` and the client

Status: Awaiting client

- **Rules from generated data.** `CommandTreeOracle facts` lists every rule of
  the `GAME_RULE` registry (58 with the default features) with its type and
  default, and now an integer rule's bounds from its argument
  (`IntegerArgumentType`). `Valimc.World.GameRules` builds its table from
  those facts; the hand table is gone. That fixed one default:
  `tnt_explosion_drop_decay` is false in 26.3, so TNT now drops every block
  it destroys.
- **Storage.** The clock keeps the three rules it runs (`advance_time`,
  `advance_weather`, `natural_health_regeneration`) in its record. Every
  other rule lives in the world's `settings.json` (`game_rules`), written by
  the settings owner (`Settings.put_rule/2`, so two changes never race) and
  published after the write. The file is refused at start when it holds an
  unknown rule, a clock rule, a wrong type or a value out of bounds.
- **`/gamerule`** (`GameRuleCommand`) runs every rule, short or namespaced.
  The tree's bounds reject a value out of range with brigadier's error. A
  query or set answers 1/0 for a boolean rule and the value for an integer
  rule; setting the current value fails with `commands.gamerule.not_set`.
- **The client.** The login packet carries `reduced_debug_info`, the death
  screen (`!immediate_respawn`) and `limited_crafting`. A change runs
  `MinecraftServer.onGameRuleChanged`: entity event 22/23 to each player on
  its own entity, game events 11 and 12 to every player. The game rule
  screen works: `REQUEST_GAMERULE_VALUES` answers a gamemaster with
  `game_rule_values`, and `set_game_rule` sets each known rule whose text
  parses (`GameRule.deserialize`), telling every operator
  `commands.gamerule.set`. Both run in the player's command queue, off the
  group, since they read and write the settings owner; a request from a
  player below level 2 is logged and dropped, as vanilla does.

Tests: "every 26.3 game rule comes from the generated facts …", "stored game
rules keep their type and bounds …", "gamerule runs every rule …"
(`world_settings_test.exs`); "the client's game rule screen and the rules
the client reads" (`command_connection_test.exs`).

Client scenarios (M4's first client run):
- Open Game Rules from the pause menu as an operator: the values match the
  server's; change Keep Inventory and Random Tick Speed there, and
  `/gamerule` shows the new values.
- `/gamerule reduced_debug_info true`: F3 shows the reduced screen at once.
- `/gamerule immediate_respawn true`, then die: no death screen.

## VMC-006d2 — player rules

Status: Awaiting client

- **`keep_inventory`** (`Player.dropEquipment`, `restoreFrom`): the
  inventory stays, Curse of Vanishing included, and no orbs drop; the
  respawned player keeps its items and experience. The cursor and the
  crafting grid still drop, as they leave with the menu. A spectator's death
  keeps everything too, as vanilla's `die` skips its loot.
- **`fall_damage`, `fire_damage`, `drowning_damage`, `freeze_damage`**
  (`Player.isInvulnerableTo`): a player is immune to the damage types of
  `is_fall`, `is_fire`, `is_drowning` and `is_freezing`.
- **`pvp`** (`ServerPlayer.canHarmPlayer`): a hit whose attacker is a player
  is ignored.
- **`show_death_messages`**: off, the death screen is empty and nothing is
  broadcast or logged.
- **`respawn_radius`**: the spawn search reads the rule.
- **`block_drops`** (`Block.popResource`, `popExperience`): no items, orbs or
  infested silverfish from mining, support breaks, explosions, harvests,
  shearing and transformer loot. Container contents still spill, as vanilla.
- **`log_admin_commands`**: the console no longer logs other sources'
  feedback broadcasts when off.
- **`max_block_modifications`**: the limit of `/fill`, `/clone` and
  `/fillbiome`.
- **`player_movement_check`** (`shouldCheckPlayerMovement`): off, neither
  "moved too quickly" nor "moved wrongly" corrects a move; a new collision
  still does. The kernel reports both verdicts (`accepted_unchecked`).

Deviation: with `pvp` off a player's arrow still counts as landed on
another player (it does not bounce off), though it deals no damage.

Tests: "a kept inventory stays …" (`inventory_test.exs`), "pvp off ignores
a player's hit …" (`game_rules_player_test.exs`), "keep_inventory keeps
items and experience …" (`player_lifecycle_connection_test.exs`).

Client scenarios (M4's first client run):
- `/gamerule keep_inventory true`, die with items and levels: nothing
  drops; after respawning the hotbar and the level are as before.
- `/gamerule show_death_messages false`, die: the death screen has no
  message and chat stays quiet.
- `/gamerule fall_damage false`, jump from 20 blocks: no damage.
- `/gamerule block_drops false`, mine stone: no cobblestone.

## VMC-006d3 — world and mob rules

Status: Awaiting client

- **`random_tick_speed`** (`ServerChunkCache.tickChunks`): each group's
  random phase reads the rule every tick; a test scope may still fix its own
  speed. `VALIMC_RANDOM_TICK_SPEED` is now the rule's configured value.
- **`universal_anger`**: the mob simulation's level rules carry it (the
  piglin, zombified piglin and neutral goals already read it).
- **`forgive_dead_players`**: piglins' `StopBeingAngryIfTargetDead` and
  `StartCelebratingIfTargetDead` keep a dead player as their target when
  off; a neutral mob targeting a player who dies stops being angry when on.
- **`global_sound_events`** (`ServerLevel.globalLevelEvent`): the end portal
  opening and the dragon's death reach every player, heard from the event
  within 32 blocks, 32 blocks toward it beyond, and where the player stands
  in another dimension; off, they are level events for players within 64
  blocks.

Deviations: vanilla's `tellNeutralMobsThatIDied` reaches every neutral mob
within 32 blocks; here only the mobs that target the dying player forgive.
The random phase caps the speed at 4,096 draws per section, as it did
before.

Tests: "a global level event is heard …", "without global_sound_events …"
(`game_rules_player_test.exs`); `growth_test.exs` and
`region_tick_test.exs` with their fixed speeds.

Client scenarios (M4's first client run):
- `/gamerule random_tick_speed 200`: crops and grass visibly speed up.
- `/gamerule global_sound_events false`, open an end portal from far away:
  only players near it hear it.

## Stored until their system exists

| Rule | Read by |
|---|---|
| `raids` | Raids (VMC-044e) |
| `spawn_patrols` | Patrol spawning (VMC-044d) |
| `spawn_wardens` | The warden (VMC-045) |
| `show_advancement_messages` | Advancements (VMC-052) |
| `command_blocks_work`, `command_block_output`, `max_command_forks`, `max_command_sequence_length` | Command blocks and functions (VMC-053) |
| `max_snow_accumulation_height` | Weather effects (VMC-039) |
| `elytra_movement_check` | Elytra flight (VMC-046) |
| `locator_bar` | The locator bar's waypoints (no ticket yet) |
| `ender_pearls_vanish_on_death` | Pearls tracked per owner (vanilla's `ServerPlayer.enderPearls`); a dead player's pearl in flight still lands |
| `spectators_generate_chunks` | Chunk streaming that loads without generating; spectators still generate |
| `projectiles_can_break_blocks` | Impact projectiles breaking chorus flowers, pointed dripstone and decorated pots (VMC-030) |
| `spread_vines` | Vines' random spread (VMC-030) |
| `limited_crafting` (server side) | The crafting recipe book (VMC-033); the client already reads it |

Reference: pinned 26.3 server jar; `GameRules` (registrations, categories,
bounds), `GameRule.deserialize`, `GameRuleCommand`,
`MinecraftServer.onGameRuleChanged`,
`ServerGamePacketListenerImpl.handleSetGameRule` and `sendGameRuleValues`,
`ClientboundGameRuleValuesPacket`, `ServerboundSetGameRulePacket`.
