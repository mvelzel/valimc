# Feature backlog

Features still to build, before they have tickets. A row is refined into tickets
when its turn on the [roadmap](roadmap.md) comes; `python3 scripts/tickets.py`
lists those. Acceptance gates need automated, actual-client and vanilla
reference scenarios. In every slice:

- Behaviour comes from pinned 26.4.1 through oracle extractors.
- Menus are durable transactions: a crash never loses or duplicates an item.
- Mobs belong to the group that owns their section; effects across groups go
  through the shared transaction primitives.

M7 takes every row that vanilla has: [VMC-098](tickets/done/VMC-098.md) holds its slices. What
stays here comes after it.

| ID | Slice | Acceptance gate |
|---|---|---|
| VMC-058 | Supervised Elixir extension API | Versioned contracts, explicit authorized mutations, bounded callbacks and isolation |
| VMC-111 | Bedrock players beside Java players ([research](bedrock.md)) | An unmodified Bedrock client plays survival with a Java client in one world; a Java-only server is no slower |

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
consistency model. Java plugin compatibility is a separate future scope.
