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

### D — Blocks, items and survival economy

| ID | Slice | Acceptance gate |
|---|---|---|
| VMC-033 | Recipe book and special recipes | Recipe book state, `place_recipe` autofill, special and component crafting outputs |
| VMC-034 | Other work blocks and tools | Stonecutter, respawn anchor, trial spawners and vaults, fishing, brushes |
| VMC-034z | The rest of the dispenser | Shulker boxes, spectral arrows, glowstone on a respawn anchor, water bottles on dirt |

### F — Operations, extensibility and qualification

| ID | Slice | Acceptance gate |
|---|---|---|
| [VMC-053](tickets/done/VMC-053.md) | The last commands | `/locate poi`, `/fetchprofile`, `/test` and the profiling commands; `scale` and other sizes of a player in `/attribute`; tables and modifiers written in `/loot` and `/item`, `/item modify` |
| VMC-054 | Resource packs, dialogs and custom payloads | Current negotiation/UI codecs and bounded processing; structure, jigsaw and test block screens |
| VMC-055 | Upgrades | Tested migration of a world to the next version |
| [VMC-056](tickets/VMC-056.md) | Metrics, tracing and tick profiling | Interactive profiler: [056a](tickets/done/VMC-056a.md); latency/tracing and reproducible workload records remain |
| VMC-057 | Load matrix | No retry storms or unbounded work under many clients |
| VMC-058 | Supervised Elixir extension API | Versioned contracts, explicit authorized mutations, bounded callbacks and isolation |
| VMC-059 | Measured performance optimization | Matched feature coverage/workloads against vanilla, Paper/Folia and relevant rewrites |
| VMC-060 | Release and compatibility certification | The [checklist](tickets/done/VMC-030.md) has nothing open but what is out of scope |

## Milestone gates and concurrency constraints

A: protocol features interoperate with the unmodified client, including
online mode.
D: a persistent survival loop with correct inventory, crafting, health, hunger,
containers, tools and environment.
F: complete compatibility matrix, operational recovery and matched performance
qualification, with every deviation documented.

No deadline or fastest-server claim is attached to this backlog. Optimize measured
bottlenecks with compact owner-local state, immutable binary sharing, ETS
observations, batched replication, bounded pure jobs and I/O workers. Introduce
native acceleration or clustering only with profiling and a defined failure/
consistency model. Bedrock and Java plugin compatibility are separate future scopes.
