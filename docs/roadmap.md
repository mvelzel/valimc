# Current work

Target: full vanilla Java 26.3 player experience (protocol 777) on Elixir 1.20.4 /
OTP 29.1.1, with Rust NIFs where native code measurably wins. This page holds the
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

## M4 — Survival progression (awaiting client)

Experience spent on enchantments, gear repaired and upgraded, potions brewed,
villages traded with and defended. Everything is implemented and
[VMC-084](tickets/VMC-084.md)'s fixture, persistence and raid tick-budget items
are met. What remains is its client run, in three parts: menus and items;
villages and raids; the fresh-world progression run.

## Now — Audit follow-up

A read of the code, the tests, the docs and the measurements after M4. In order:

1. The bugs it and the first client run found: [086](tickets/done/VMC-086.md).
2. Faster checks and fewer, better tests; one source for ticket status.
3. A section's owner in one module per concern ([089](tickets/done/VMC-089.md)),
   then `mob_section.rs` the same way.
4. Performance, each change kept only when a before/after measurement shows it:
   native hot paths (VMC-088), per-tick work ([090](tickets/done/VMC-090.md)), SIMD
   and the CPU build level.

## M5 — Next features (proposed order)

1. Spawn eggs (VMC-043), then vehicles, mounts and taming (VMC-046, VMC-043).
2. Fire spread, lightning, snow and ice (VMC-031, VMC-039).
3. Signs, books, maps and advancements (VMC-051, VMC-052).
4. The wither, the warden and the remaining mobs (VMC-045, VMC-043).
5. The remaining commands, backups and abuse resistance (VMC-053, 055, 057).
