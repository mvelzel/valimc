# Architecture

Processes define who owns state and what fails together. What an owner publishes
never grants authority: readers observe, owners decide. This page says what holds
now; the reasons and measurements are in the tickets
(`python3 scripts/tickets.py --all TEXT` finds them).

## Contexts and layering

Every module belongs to one context, a directory under `lib/valimc` (with a facade of
the same name where it has one); only the application, the root module and the NIF
module sit at the top. A module depends on its own rank and the ranks below it:

| Rank | Contexts | Holds |
|---|---|---|
| 1 | Data | Generated facts and their loader, the block registry and fact table, types, NBT, UUIDs, Java floats, the world grid, metrics |
| 2 | Protocol, Text | Wire formats, packets, item stacks and components, the codec, a hosted session's outbox; text components, SNBT, selectors |
| 3 | Physics, Living, Blocks, Menus, Txn | The physics kernel, living entities' rules, block behaviours, menus and inventories, permits and receipts |
| 4 | Entity | The entity store, views, trackers, handoffs, item physics, native mobs' rows and calls |
| 5 | World, Player, Admin, Storage, Worldgen | Groups and sections, chunk lifecycle, environment; players and their sessions; admin lists; the log, checkpoints and Anvil; generation |
| 6 | Session, Commands | The connection's view, streaming and replication; the command catalog, parser and builtins |
| 7 | Net | The connection shell, login, the listener, the console and RCON |

`scripts/check_layers.py` checks this in the public-tree audit, with a short list of
known upward edges and what removes each. A lower context that needs a higher one is
handed it as a value: `Player.Host` defines the callbacks `Session.Messages`
implements, and the kernel reads the world through `Physics.Cells`, which
`World.View` implements.

## Owners

| State or work | Owner and access |
|---|---|
| Socket, cipher, compression, login, keepalive, chunk view and streaming, forwarding what owners publish | One connection process per player, its stable address (`Net.Link`) |
| A playing player's body, inventory, menus, movement checks, mining, item use, statistics, advancements | The group owning the section the player stands in (`Player.Host`) |
| Blocks, block entities, items, orbs, objects and projectiles of an 8×8-chunk section | Its group (`World.Region`), while chunk tickets hold the section |
| Mobs | The section's `MobSection` resource in Rust, called only by its group |
| Which sections share a group | One regionizer per dimension (`World.Regionizer`); routes in the Directory's ETS table |
| Chunks that are not full yet | One generation scheduler per dimension (`Worldgen.Scheduler`), its jobs on `Worldgen.Pool` |
| Clock, weather, difficulty, who sleeps | The environment owner; immutable publications |
| Vanilla's named random sequences | `World.RandomSequences`, one process for the world; trades draw their offers from it |
| Objectives, scores, display slots, teams | `World.Scoreboard`, one process for the world, with an ETS snapshot; a group sends what play changes as one batch at a time (`Scoreboard.Feed`) |
| Maps | `World.Maps`: one shard per scheduler holds the maps whose id is its remainder. It reads who carries or sees a map from rows their sessions write, draws from published section snapshots, sends the packets itself, writes changed files together and stops ticking while nobody looks. `Maps.Explorer` keeps which structures explorer maps lead to |
| Spawn, default game mode, admin switches | The settings owner, crash-safe `settings.json`; what a world generates is `World.Spec`, from `world.json` |
| Waypoints of the locator bar | Whoever owns the entity writes its row of `World.Waypoints`: a player's session (`Player.Waypoint`), a mob's section (`Section.Waypoints`). Whichever connection first needs a dimension's rows packs them for all; each works out its own bar from those in one native call (`Session.LocatorBar`) |
| Names, admission, lifecycle | `Player.PlayerList`, never on a movement or chat path |
| Commands | A job per command (`Session.Commands`) or the console's or RCON client's process; a command block minecart's runs in a worker (`Section.CommandCarts`) |
| Data packs, their functions and recipes | `Commands.Datapacks`, which publishes the functions compiled (`Commands.Functions`) and the one table of recipes that every work block reads (`Menus.Recipes`) |
| Tags | `Data.Tags`: vanilla's compiled into the modules that name one (`tagged`), and one published term where packs change them. `Data.TagFacts` works out the generated facts vanilla makes of them. `Commands.Datapacks` has everything made of them built beside the game and swapped between two ticks of every group (`World.TagSwap`) |
| `/schedule`, the load and tick functions | `Commands.GameLoop`, one task per tick at most, none in a world without them |
| Encoding, transfers, login checks | Bounded worker pools |
| Log and checkpoints | Log stripes (`Storage.Log`) and checkpoint tasks |
| Profiling | One bounded observer behind a local LiveView endpoint ([profiling](profiling.md)) |

Ingress is bounded by `active: :once`, a window of packets waiting at the group (in one
message a player, which takes along what came since: `Player.Inputs`), rate windows,
frame caps per phase, a heap limit and a look at every connection's mailbox twice a second
(`Player.Backlog`); an overloaded connection is shut down and still saves. Caps live in
`config/config.exs`. Supervision is five domain supervisors under a `rest_for_one`
root: infrastructure, storage, world, players, network.

### Processes that wait

A module with a `receive` of its own says `@compile :no_recv_opt`; the audit checks it.
Erlang otherwise marks where in the mailbox a fresh reference was made, and in OTP up to
29.2.1 a process that holds one such reference while it makes eight others can lose its
messages or take the whole VM down ([VMC-057b](tickets/done/VMC-057b.md)). `GenServer.call` is
safe: it holds one at a time.

Errors are `{:error, {:retry | :reject | :conflict | :invalid, detail}}`, classified
where they are made (`Data.Error`).

## Sections and groups

An 8×8-chunk **section** is the unit of storage, generation and light. A **group**
process owns a connected set of sections of one dimension and is the unit of ownership,
time and durability. Its routing key is `{dimension, sx, sz}`; its epoch names one
incarnation, and handles or messages of an older one are stale.

A section's state is a `World.RegionData`: publication table, blocks, block entities,
containers, entities, commit state (`RegionStorage`) and job table (`Jobs`: at most one
background job per kind, each with a token, monitor and deadline). `World.Region` is the
process; `RegionData` loads a section, runs its tick phases and answers its calls. What
those do is in one module per concern under `World.Section`:

| Module | Concern |
|---|---|
| `Section` | What the others share: routes inside the group, store commits, drops, jobs |
| `Rules` | Block changes: proposal, the native rules run, its effects and publication |
| `Machines` | Dispensers, droppers, crafters, hoppers |
| `Mobs`, `Merchants`, `Leashes` | The mob tick's results and players' uses on mobs; trades; leash knots |
| `Shots`, `Arena` | Projectiles, clouds, explosions, mob attacks; the End's fight |
| `Items`, `Plans` | Movement and burning of stored entities; the one planned change to the item store and bodies leaving the section |
| `Uses`, `Menus` | Players' uses on blocks; opening menus |

Within a group everything is a plain call: block rules read and write across section
borders and stop at the group's edge, and an effect on a sibling section applies between
tick phases. The group hosts the sessions of the players standing in it, so a pickup,
placement or container click changes inventory and world in one callback and is durable
in one record. Effects a world call raises on a player wait until its callback settles.
A group that crashes takes its sections down and disconnects its players; sections load
again from the log.

The regionizer applies Folia's rule at section size: a loaded section joins every group
with a loaded section beside it, so separate groups keep their loaded chunks at least
nine chunks (129 blocks) apart, farther than anything in one reaches. It only decides; groups move sections at tick boundaries, one
change at a time, and a group retires only when the regionizer's record of it is empty.

Sections and players move between groups in one transfer: adopt, held, release. The
giver waits until its frames are durable, sends state, tables and resource ownership in
one message, and keeps the players until the target holds them. Messages for a section
or player that left follow the current route; a call is relayed and its caller watches
the group that received it.

## Reads and commits

- **Snapshots.** After a change, and before any client hears of it, the owner publishes
  an immutable snapshot per chunk: a Rust handle sharing copy-on-write sections with the
  store. Physics, spawning and portals read snapshots through `World.View` without
  calling an owner. A chunk that is not loaded fails closed. Commits are fenced instead:
  observations for placement, mining and commands carry section revisions.
- **One log.** Every owner commits to one striped write-ahead log (`Storage.Log`), a group
  all its sections and players as one record. Owners adopt, publish and answer at once
  and cut a frame every half second, holding only the records that changed, named as they
  change. A crash loses at most the last frames, never half of an interaction.
- **Checkpoints.** A task folds a section's frames into its file and tells the log what
  is covered. The simulation never waits for the disk; a load reads the checkpoint and
  its uncovered frames.
- **Backups.** `Storage.Backup` copies the checkpoints, then every log stripe up to one
  shared instant, so a copy made while the server runs equals a crash at that moment
  (`Storage.Restore` puts one back). `Storage.WorldFolder` locks a world to one server
  and refuses a format or Minecraft version it does not read.
- **Between groups.** Entity handoffs and box edits use `Txn.Permits` (one permit table)
  and `Txn.Receipts` (one idempotency classifier). The source withdraws into a durable
  intent, the destination adopts and records a receipt in the same frame, and the source
  clears its intent only on that durable receipt. Never fabricate recovery evidence or
  roll back one side.

Mob and item motion reaches a frame at most every thirty seconds; tick counters go with
checkpoints, at the latest after five minutes. Entity records carry a uuid, never a
network id. A player's file is the checkpoint of its own keyed records (`Player.State`).
Worlds stored before the shared log are refused with an error. Vanilla worlds are
imported and exported offline (`mix valimc.import`, `mix valimc.export`); what ValiMC
does not model is kept for export.

## The tick

A group ticks as vanilla's level does, at the world's game time, each phase over all its
sections before the next (`World.TickPipeline`): natural spawning (`World.Spawning`),
scheduled block and fluid ticks, random ticks, block events, entities, moving pistons and
bells, hoppers and jukeboxes, cooking. One native call draws the random ticks of all
sections. So does one with the mobs' turns, whose threads take sections too far apart to
touch the same mobs side by side, each once its earlier neighbours are done
(`World.MobTurns`); all else runs in the group, one section after another. Only chunks a
simulation ticket covers tick, and a section in which a phase would change nothing is not
entered. `Region.step/2` drives ticks deterministically in tests.

- **Blocks.** Shape updates, survival, neighbour updates, fluids, redstone and pistons run
  in one native call per commit over the group's stores, in vanilla's order. Blocks with
  effects of their own keep `Blocks.Behaviour` callbacks. Scheduled ticks sit in
  per-chunk containers, as vanilla's `LevelTicks`.
- **Entities.** `Entity.Store` holds each entity a section owns by network id, one
  durable record each. Items and orbs have their own records, other types are bodies
  (`Entity.Body`), and a mob's entry is only its routing and a `NativeBody` row. Items
  whose tick would change only their age, and minecarts standing alone, rest until something
  near them changes.
- **Mobs.** One native call per section runs every mob in id order: AI, path search,
  travel, pushing, living rules. Each draws from its own saved random. What a mob does
  beyond itself comes back as effects, which `Section.Mobs` applies. Its steps, landings
  and particles matter only to players near: the call packs those one is near enough to
  hear or see (`mobs::cue`) into one binary for the sessions. The mobs of the
  sections around, within three chunks of one that turns, are guests of the call
  (`section::guests`): sensed, pushed and hit as its own, without a turn there, and then
  home again; those it changed come back to Elixir as `visited`. Only sections of its
  class tick meanwhile, and none of those has the same guests. An entity a plan
  holds still is only seen, as a copy.
- **Riding.** A vehicle's body lists its riders, and its section answers them
  (`Section.Riding`). Mobs ride in the native call, on mobs or on the section's other
  vehicles; a player's session keeps a copy of its vehicle that the section renews every
  tick, and is hosted by that section's group. A boat's driver's client moves it
  and its section checks each move; a minecart moves itself. A vehicle that leaves with its player, out of the game
  or through a portal, is part of the player's state until a section takes it in.
- **Hurt.** Every hurt of a mob goes through its section (`Entity.Combat`), every hurt of a
  player through its session (`Player.Hurt`). Projectiles move in one kernel call per
  section; `Section.Shots` applies their hits.
- **Replication.** The owner keeps one tracker per entity and encodes each change once for
  every observer, into one frame per section and tick. Connections keep which entities
  they observe (`Session.EntitySight`), by a few numbers an entity published for that, and
  forward the frames without decoding: a native call picks the packets of those a client sees and
  frames them for its socket. A view is read only where one spawns or resyncs. A mob that
  only moved changes no term but its entry: where a chunk's mobs are, and what an observer
  spawns each with, is one binary its section writes in Rust (`Entity.Sheet`).
- **Events.** Sounds, swings, changed blocks and what sessions send go through the group's
  outbox (`World.Outbox`): noted once for each place or connection, and sent after the
  callback, each connection's in one message that becomes one write. What goes to a crowd is
  packed once and shared. While more messages wait it gathers for up to 5 ms.

## Chunks

Tickets, as vanilla's `TicketType`s, drive load, simulation and unload
(`World.Tickets`). A connection's view and simulation, `/forceload`, portals and
teleports hold them; untimed ones end with their holder. A section without tickets or
work in flight saves and leaves its group after `region_unload_delay_ms`, a few a tick, so that
a crowd that leaves holds no one up; one loaded for the log alone leaves as soon as the log no
longer needs it. A group that stops writes its sections' checkpoints side by side. One that keeps
crashing after a load backs off and is poisoned after five failures. A saved entity that
can't be read is logged and set aside in the dimension's `unreadable/` folder; its section
loads without it.

Chunks stream in vanilla's acknowledged batches. An owner publishes each chunk's packet
beside its snapshot; the connection reads it there, asks for missing ones with
`send_request` and never waits.

A section never generates on itself: it tells the dimension's scheduler which absent
chunks its tickets want. The scheduler owns every chunk's status, its proto chunk as a
native cell and the structure starts, and starts jobs in the order of
`Worldgen.Frontier`: urgent chunks, then the nearest to a player and ahead of them.
Terrain holds its chunk, a decoration its 3×3; conflicting decorations run one after
the other. Full chunks reach a group in deliveries with credit (one unacknowledged at a time, of
32 to 128 chunks, the more the longer the group took for the last), and the scheduler forgets a chunk once its frame is durable. Until then
it reads as absent.

Proto chunks are not durable: a graceful stop snapshots them, a crash generates again.
Past `worldgen_proto_cells` the idle ones are dropped or spill to a scratch file. A
chunk made again beside saved ones drops its writes there, as vanilla does.

## Data, commands and text

Each fact has one generated source and one decoding module (`use Valimc.Data.Facts`,
which checks its release stamp); `Data.Version` is the single version module.
`Data.Blocks` owns block identity and `Data.BlockFacts` every per-state fact.
Files too large for terms, and those Rust parses, are read at run time by their owner.

A command is parsed over the Brigadier tree, resolved over published snapshots, executed
through owner operations and answered through its `Commands.Source`'s sink. `/fill`,
`/clone` and `/place` lock their cells in every owner, then all commit or all abort
(`World.BoxEdit`). A line, with every function it calls, runs through one queue
(`Commands.Engine`) in the process that runs it, never a group's or a connection's:
its commands keep vanilla's order, and the groups go on ticking between them.
`Valimc.Text` builds components; gameplay depends on it, not on the
command layer.

## Elixir and Rust

Elixir owns sockets, sessions, ownership, scheduling, transactions, persistence and most
gameplay decisions. Rust owns dense data and CPU-heavy work: a pure `valimc_core` crate
behind the NIF crate `valimc_nif`.

| Rust | Holds |
|---|---|
| Block storage | Paletted sections, snapshots, chunk packets, column images, Anvil palettes, disk NBT reading |
| Generation and light | Terrain, decoration, structures, `/locate`; light per chunk, joined across faces and updated within a budget |
| Block rules | Shape updates, survival, fluids, redstone, pistons, placement states |
| Physics | One kernel for players, items, mobs and projectiles: collision, fluids, travel, contacts |
| Mobs | Bodies, living state, minds, path search, census, records and trackers (`MobSection`); what their turns read (`MobWorld`, one per group) |
| Spawning | Spawn attempts, caps and despawning over the group's `MobWorld` |

Packet and file compression, AES-CFB8, network NBT and NBT writing stay in Elixir.

NIF rules:

- One shim module per domain and one arity per NIF. Oracle and benchmark NIFs live in
  `parity` modules, built only with the `parity` cargo feature.
- A call on a normal scheduler stays under about 1 ms for any input; batch, never one call
  per position. One whose cost grows with its input has a dirty twin, picked by
  `Native.dispatch/3` from measured costs. Generation runs on background threads at a
  lower priority, so it takes only the CPU the simulation leaves.
- Results are `{:ok, value}`, `:ok` or `{:error, atom}`; a broken invariant raises.
- Mutable state is a `ResourceArc` that refuses any process but its owner and changes
  owner only by a handoff. Shared state is immutable behind an `Arc`, or lent to one job
  at a time.
- Positions cross as packed big-endian binaries, large outputs without a copy.
- Input from the wire or disk is checked with bounded lengths and no panicking unwraps.
  Every NIF has parity tests against the Elixir reference or vanilla dumps.

Pumpkin (GPL-3.0) is a design inspiration only; ValiMC's Rust is clean-room from pinned
vanilla behavior. See [research](research.md).
