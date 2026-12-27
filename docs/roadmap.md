# Current work

Target: full vanilla Java 26.3 player experience (protocol 777) on Elixir 1.20.5 /
OTP 29.2.1, with Rust NIFs where native code measurably wins. This page holds the
goal and the order of work. A ticket's status is only in the ticket:
`python3 scripts/tickets.py` lists the open ones. The [backlog](backlog.md) lists
features without a ticket and [compatibility](compatibility.md) what is missing.

## M1 — Foundations (complete)

VMC-062..069 replaced the preview's flat-world edit map, fsync-bound region writes, per-feature
transfers, mailbox block reads and monolithic connection with sections, group commit, one
transaction engine, snapshots, a game-time tick pipeline, the entity model and a generated registry;
see [architecture](architecture.md).

## M2 — Real worlds (complete)

VMC-010, 020..025, 026, 027, 028, 029c, 053 and 070..075 generate vanilla's overworld, Nether and
End live (terrain, features, structures, loot) with portals, world settings and the world-generation
commands; the gate is in [VMC-025](tickets/done/VMC-025.md#m2-milestone-gate-october-21-2026). Commands
on M3 systems (VMC-053h, k–n) move with those systems. Generation and tick time stay matched against
vanilla and Pumpkin, at least in Pumpkin's range.

## Foundations II (complete)

VMC-077 audited the code after M2 and rebuilt its foundations: everything that interacts shares one
owner (groups of 8 × 8 sections that merge and split, with players, entities and blocks inside), one
atomic frame per owner per tick in one striped log, one entity store, one block fact table, Rust
kernels for physics, block rules, light and generation scheduling, and a layered module layout. The
final client run and its rechecks passed; see [VMC-077](tickets/done/VMC-077.md).

## M3 — Survival core (complete)

VMC-015i, 026d, 029d–e, 031a–b, 032b, 034n4, 037n–o, 039a–c, 040a, 041a–b, 042a–b, 043a–e,
044a, 045a and 047a–049a give a survivable world: mobs, combat, spawning, fluids, farming,
redstone and the dragon fight. VMC-081 moved simulation into Rust. The gate is in
[VMC-078](tickets/done/VMC-078.md#closure-october-31-2026), its findings in [VMC-083](tickets/done/VMC-083.md).

## M4 — Survival progression (complete)

Experience spent on enchantments, gear repaired and upgraded, potions brewed,
villages traded with and defended, raids won. The gate, with what its five
client runs saw and did not, is in [VMC-084](tickets/done/VMC-084.md).

## Audit follow-up

A read of the code, the tests, the docs and the measurements after M4. In order:

1. The bugs it and the client runs found: [086](tickets/done/VMC-086.md),
   [091](tickets/done/VMC-091.md), [092](tickets/done/VMC-092.md),
   [093](tickets/done/VMC-093.md), [094](tickets/done/VMC-094.md),
   [095](tickets/done/VMC-095.md). Done.
2. Faster checks and fewer, better tests ([087](tickets/done/VMC-087.md)); one
   source for ticket status. Done.
3. A section's owner in one module per concern ([089](tickets/done/VMC-089.md)),
   and `mob_section.rs` split the same way ([088](tickets/done/VMC-088.md)). Done.
4. Performance, each change kept only when a before/after measurement shows it:
   native hot paths (088), per-tick work ([090](tickets/done/VMC-090.md)), SIMD
   ([082](tickets/done/VMC-082.md)) and a new [baseline](performance.md) are done.
   Which CPU level a release is built for remains; it needs the hosted server.

## M5 — A full world (complete)

Every mob of 26.3 lives; players ride, tame, sail and glide; fire, lightning and snow
change the world; signs, books, maps, banners, statistics and advancements work; the
wither and the warden fight; and an operator has the commands, functions, backups and
import and export to run it. The slices and the gate are in
[VMC-096](tickets/done/VMC-096.md).

## M6 — Nothing missing for players (complete)

A survival player runs into nothing that is not there: a
[checklist](tickets/done/VMC-030.md) knows of all that vanilla has, and what it still lacks
is an operator's or M7's. The recipe book and the special recipes, fishing, trial spawners
and vaults, the last work blocks, brushes, cushions and spectators work, and two real
clients played together. The slices and the gate are in [VMC-097](tickets/done/VMC-097.md).

## M7 — A public server (complete)

Strangers can join and an operator can trust it: signed chat, the settings of
`server.properties`, resource packs and dialogs, packs that change any part of the game, the
last commands and screens, hardcore worlds, many players, a matched comparison of speed, a
path to the next version, and a last pass over the checklist. That meets the vanilla goal.
The slices and the gate are in [VMC-098](tickets/done/VMC-098.md).

## Now — Speed

Milestones are over until the server follows vanilla to 26.4. The work is speed: shorter ticks,
sooner answers and above all more players on one server than any other carries, measured against
the newest Pumpkin ([VMC-100](tickets/VMC-100.md)). Extensions in Elixir (VMC-058) come beside it.
