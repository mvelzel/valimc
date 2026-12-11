# VMC-006d — Stored game rules

Status: In progress
Milestone: M4
Depends on: [VMC-085](VMC-085.md) (the first stored rule), [VMC-053](VMC-053.md) (`/gamerule`).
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

Status: Planned

`keep_inventory`, `fall_damage`, `fire_damage`, `drowning_damage`,
`freeze_damage`, `pvp`, `show_death_messages`, `respawn_radius`,
`ender_pearls_vanish_on_death`, `block_drops`, `log_admin_commands`,
`max_block_modifications`, `player_movement_check` and
`spectators_generate_chunks` where their systems already run.

## VMC-006d3 — world and mob rules

Status: Planned

`random_tick_speed`, `spread_vines`, `projectiles_can_break_blocks`,
`universal_anger`, `forgive_dead_players` and `global_sound_events` in the
Rust rules and mob simulation.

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
| `limited_crafting` (server side) | The crafting recipe book (VMC-033); the client already reads it |

Reference: pinned 26.3 server jar; `GameRules` (registrations, categories,
bounds), `GameRule.deserialize`, `GameRuleCommand`,
`MinecraftServer.onGameRuleChanged`,
`ServerGamePacketListenerImpl.handleSetGameRule` and `sendGameRuleValues`,
`ClientboundGameRuleValuesPacket`, `ServerboundSetGameRulePacket`.
