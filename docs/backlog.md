# Feature backlog

Features still to build, before they have tickets. A row is refined into tickets
when its turn on the [roadmap](roadmap.md) comes; `python3 scripts/tickets.py`
lists those. Acceptance gates need automated, actual-client and vanilla
reference scenarios. In every slice:

- Behaviour comes from pinned 26.3 through oracle extractors.
- Menus are durable transactions: a crash never loses or duplicates an item.
- Mobs belong to the group that owns their section; effects across groups go
  through the shared transaction primitives.

### A — Session and protocol

| ID | Slice | Acceptance gate |
|---|---|---|
| VMC-008 | The rest of data packs | Recipes, item modifiers, other tags and registries of packs, sent to clients through a play-phase reconfiguration; pack advancements on the screen |
| VMC-009 | Signed chat and command signatures | Profile keys, vanilla validation and acknowledgments, verified command signatures, proxy policy ([VMC-007c](tickets/VMC-007c.md)) |
| VMC-016b2 | Spectators | Spectator camera and teleport, mode switches end item use, spectators hidden from peers as vanilla |

### D — Blocks, items and survival economy

| ID | Slice | Acceptance gate |
|---|---|---|
| VMC-030 | Behaviour catalog | Every 26.3 block's behaviour tracked in one coverage matrix (VMC-029d starts it) |
| VMC-033 | Recipe book and special recipes | Recipe book state, `place_recipe` autofill, special and component crafting outputs |
| VMC-034 | Other work blocks and tools | Stonecutter, respawn anchor, trial spawners and vaults, fishing, brushes |
| VMC-034z | The rest of the dispenser | Shulker boxes, spectral arrows, glowstone on a respawn anchor, water bottles on dirt |

### E — Entities, machines and coupled mechanics

What M5 left out, from the "Differences" and "Not done" parts of its tickets. Small
on their own; the ones a player hears or sees come first.

- **Seen by players:** stingers in others, Glowing and Silent on any entity,
  the wither's bar with its hover text, displays drawn when their chunk loads late.
- **Hands:** a block placed into a mob, boat or minecart is not refused by the server;
  minecarts do not push armour stands; same-item armour swaps make no sound.
- **Vehicles:** boats take no lead and are not pushed by an empty minecart; detector
  rails lag up to a second over a section border; a comparator reads an unopened loot
  minecart as empty; TNT minecarts and arrows on frames blame nobody.
- **Mobs across sections:** many looks for others (bees, frogs, wither heads, warden
  suspects, cubes pushing) see their own section only, and an owner in another group
  counts as away.
- **Burning things** hit by water: projectiles in a cauldron, stands under a splash,
  entities on powder snow.
- **Cushions** (new in 26.3): placed in sixteen colours and sat on.
- **Mobs' small habits:** golems that weather while dying, snow left by a dying snow
  golem, chorus fruit and stew on foxes, a parrot's gift, babies of pack spawns, the
  equipment of a structure's zombies and drowned, a bat without AI that hangs from the top
  of its block.
- **Riders and spears:** a spear's charge passes boats and minecarts, and mobs of the next
  section; two happy ghasts with riders pass through each other; cushions are not built.
- **Quiet falls:** a passenger's landing makes no sound of the block; items, orbs, boats and
  projectiles raise no bubbles in a bubble column.
- **Game events** nobody raises yet: `/setblock … destroy`, spawners, evokers, a
  campfire's finished food, shears on tripwire and vines.
- **World files:** the wandering trader's timer, warden warnings, `DeathLootTable` on
  mobs, a moving piston caught by an explosion.
- **Speed:** 1,000 armour stands cost 3.8 ms a tick and twenty held maps in one owner
  11 ms; felling a forest of 600 oaks in one tick makes about seven slow ones.

### F — Operations, extensibility and qualification

| ID | Slice | Acceptance gate |
|---|---|---|
| [VMC-053](tickets/done/VMC-053.md) | The last commands | `/waypoint`, `/recipe`, `/locate poi`, `/fetchprofile`, `/test` and the profiling commands; `scale` and other sizes of a player in `/attribute`; tables and modifiers written in `/loot` and `/item`, `/item modify` |
| VMC-054 | Resource packs, dialogs and custom payloads | Current negotiation/UI codecs and bounded processing; structure, jigsaw and test block screens |
| VMC-055 | Upgrades | Tested migration of a world to the next version |
| [VMC-056](tickets/VMC-056.md) | Metrics, tracing and tick profiling | Interactive profiler: [056a](tickets/done/VMC-056a.md); latency/tracing and reproducible workload records remain |
| VMC-057 | Load matrix | No retry storms or unbounded work under many clients |
| VMC-058 | Supervised Elixir extension API | Versioned contracts, explicit authorized mutations, bounded callbacks and isolation |
| VMC-059 | Measured performance optimization | Matched feature coverage/workloads against vanilla, Paper/Folia and relevant rewrites |
| VMC-060 | Release and compatibility certification | Every block/item/entity/menu/mechanic/command/gamerule has a tested coverage status |

## Milestone gates and concurrency constraints

A: protocol features interoperate with the unmodified client, including
online mode.
D: a persistent survival loop with correct inventory, crafting, health, hunger,
containers, tools and environment.
E: behavior coverage for every current block/item/entity, including machines
across boundaries, handoff, failures and scheduler counts. Simplified fast
redstone does not establish vanilla semantics; this holds for M3's redstone too.
F: complete compatibility matrix, operational recovery and matched performance
qualification, with every deviation documented.

No deadline or fastest-server claim is attached to this backlog. Optimize measured
bottlenecks with compact owner-local state, immutable binary sharing, ETS
observations, batched replication, bounded pure jobs and I/O workers. Introduce
native acceleration or clustering only with profiling and a defined failure/
consistency model. Bedrock and Java plugin compatibility are separate future scopes.
