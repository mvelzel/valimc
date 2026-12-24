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
| VMC-008 | Data-pack registries and reload | Pack registries and tags sent to clients, play-phase reconfiguration and `/reload` without stale caches |
| VMC-009 | Signed chat and command signatures | Profile keys, vanilla validation and acknowledgments, verified command signatures, proxy policy ([VMC-007c](tickets/VMC-007c.md)) |
| VMC-016b2 | Live mode transitions and spectator visibility | Spectator camera and teleport, mode switches end item use, spectators hidden from peers as vanilla |

### D — Blocks, items and survival economy

| ID | Slice | Acceptance gate |
|---|---|---|
| VMC-030 | Behaviour catalog | Every 26.3 block's behaviour tracked in one coverage matrix (VMC-029d starts it) |
| VMC-031 | Fire spread and burnout | Fire spreads, burns blocks out and goes out as vanilla (flow is VMC-031a) |
| VMC-033 | Recipe book and special recipes | Recipe book state, `place_recipe` autofill, special and component crafting outputs |
| VMC-034 | Other work blocks and tools | Stonecutter, composter, respawn anchor, trial spawners and vaults, fishing, brushes, spyglass |
| VMC-034z | The rest of the dispenser | Buckets of powder snow and of fish, axolotls, tadpoles and sulfur cubes, shulker boxes, wither skulls, spectral arrows, glowstone on a respawn anchor, water bottles on dirt |
| VMC-039 | Weather effects | Snow and ice forming, lightning and thunder effects (growth is VMC-039a) |

### E — Entities, machines and coupled mechanics

| ID | Slice | Acceptance gate |
|---|---|---|
| VMC-043 | Mob families beyond M3 | Horses and llamas, goats, frogs, camels, armadillos, sniffers, breezes and the rest; every 26.3 entity tracked. Spawn eggs, by hand, on a spawner and from a dispenser |
| VMC-045 | The wither and special entities | The wither, the warden and 26.3 variants and archetypes with durable lifecycle (the dragon is VMC-045a) |
| VMC-046 | Boats, minecarts, mounts and pushing | Rails/vehicle physics, passengers, collision, portals and handoff parity |
| VMC-051 | Maps, books, signs, sounds and game events | Bounded content, client metadata updates, banners and persistent data; exploration maps from container loot (VMC-072c) |
| VMC-052 | Advancements, statistics and scoreboards | Triggers/rewards/criteria, objectives, persistence and visibility |

### F — Operations, extensibility and qualification

| ID | Slice | Acceptance gate |
|---|---|---|
| [VMC-053](tickets/done/VMC-053.md) | Vanilla command families | Parsers/selectors/permissions/suggestions, command blocks/functions and exact errors |
| VMC-054 | Resource packs, dialogs and custom payloads | Current negotiation/UI codecs and bounded processing |
| VMC-055 | Upgrades, backups, recovery and shutdown | Tested migration/rollback and durable acknowledged world/player state |
| [VMC-056](tickets/VMC-056.md) | Metrics, tracing and tick profiling | Interactive profiler: [056a](tickets/done/VMC-056a.md); latency/tracing and reproducible workload records remain |
| VMC-057 | Malformed/abusive clients and load matrix | No cross-player failures, retry storms or unbounded work/allocation |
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
