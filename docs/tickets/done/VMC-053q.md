# VMC-053q — The rest of `/execute`, block and entity NBT, and the remaining commands

Status: Done
Milestone: M6 commands
Depends on: VMC-053, VMC-052b, VMC-005 block entities, VMC-043 mobs.

ValiMC runs most of vanilla's commands, but `/execute` changes only the place
and the player it runs as, no command reads or writes the data of a block or an
entity, and fifteen commands on systems that exist are missing. This ticket
adds them, in child tickets that land one by one. Functions, `/schedule`,
`/return`, `/datapack`, `/reload` and command blocks follow in VMC-053r, so
nothing here may need a player as its source.

## What vanilla has and ValiMC does not

| Command | Needs | Where |
| --- | --- | --- |
| `data` | NBT paths, command storages, whole compounds of blocks and entities | VMC-053q1 |
| `tag`, selectors' `tag=` and `nbt=` | tags on every entity and player | VMC-053q1 |
| `setblock`/`fill … destroy` and block data in `setblock`, `fill`, `clone`, block predicates | block entities written with their block | VMC-053q2 |
| `summon` with any data | the same entity loading as `/data` | VMC-053q2 |
| `execute`: every other modifier, condition and store | an entity that is not a player as the source | VMC-053q3 |
| `bossbar` | boss bars that outlive a boss, saved with the world | VMC-053q3 |
| `damage`, `enchant`, `rotate`, `spawnpoint`, `spreadplayers`, `swing`, `random` | calls on systems that exist | VMC-053q4 |
| `attribute`, `spectate` | attributes and a camera kept for a player | VMC-053q6 |
| `item`, `loot` | slots of blocks and entities, loot tables run from a command | VMC-053q5 |
| `ride`, `execute on vehicle\|controller\|passengers` | riding (VMC-046a, landed) | VMC-053q3 |
| `waypoint` | the locator bar and its waypoint transmitters, which ValiMC lacks | out |
| `recipe` | recipes given and taken by command | out |
| `function`, `schedule`, `return`, `datapack`, `reload`, `execute if function` | functions | VMC-053r |
| `execute if predicate`, `loot`/`item modify` with inline tables and modifiers | loot conditions and functions given by data | out, named in VMC-053q5 |
| `locate poi` | points of interest found by distance over unloaded chunks | out |
| `compute`, `fetchprofile` | the number providers of 26.3's data packs; Mojang's profile service | out |
| `debug`, `jfr`, `perf`, `test` | vanilla's own profiler and game tests | out |

Acceptance:

- Each child's commands give vanilla's results and messages: one oracle runs the
  same command scripts on the pinned dedicated server and on ValiMC.
- Data of a block or an entity is read and written in the group that owns it; a
  command waits in its own process and never holds up a group or a session.
- Work is bounded where vanilla bounds it (`max_block_modifications`,
  `max_command_forks`, 32,768 blocks for `if blocks`).

Decisions:

- The oracle is the server itself. `CommandScriptOracle` boots the pinned
  dedicated server on a flat world with frozen ticks and runs
  `scripts/command_scripts/*.txt`; `check_command_scripts.exs` runs them in a
  started ValiMC and compares every result and message. A case is one line of
  text, so later command tickets (VMC-053r) add to it at no cost.

Client: the scenarios of the child tickets, in one handoff.

Client run 5, December 24, 2026: its command scenes passed on the client; what they change is compared with vanilla by the stages.
