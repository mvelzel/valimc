# VMC-053r — Functions, data packs, `/schedule` and command blocks

Status: Done
Milestone: M6 commands
Depends on: VMC-053q (commands from any source), VMC-052c (advancements),
VMC-047 and VMC-048 (redstone).

ValiMC runs one command at a time, typed by someone. This ticket adds commands
that a world runs by itself: `.mcfunction` files of the world's data packs, run
by a command, every tick, at a load, at a set time or by an advancement, and
command blocks. It lands in child tickets, one by one.

## What vanilla has, and where it goes

| Part | Where |
| --- | --- |
| Function files, macros, function tags, `/function` with arguments and `with block\|entity\|storage` | [VMC-053r1](VMC-053r1.md) |
| `/return`, `/return fail`, `/return run`, `/execute if\|unless function` | VMC-053r1 |
| `#minecraft:load`, `#minecraft:tick`, `/schedule function`, `/schedule clear`, saved with the world | VMC-053r1 |
| Packs in folders and zips, their metadata, overlays and filters; `/datapack`, `/reload` | VMC-053r1 |
| Impulse, chain and repeating command blocks, their screen, output and comparator signal | [VMC-053r2](VMC-053r2.md) |
| `execute if\|unless predicate`, predicates, loot tables and advancements of packs, functions as rewards | [VMC-053r3](VMC-053r3.md) |
| The command block minecart | VMC-046b3, which uses the runner of VMC-053r2 |
| `/debug function`, function profiling | out: vanilla's own tracer |
| `run_function` of an enchantment, function-running test environments | out: ValiMC's enchantments are vanilla's, compiled in |

## Decisions

- **One execution queue.** A command line, with everything it calls, runs in one
  process through one queue, as vanilla's `ExecutionContext`: its bounds
  (`max_command_sequence_length`, `max_command_forks`) hold for the whole run,
  nested functions included.
- **Where it runs.** A function runs in the process of whoever called it; what
  the world runs by itself has a process of its own (below). It is never a group or
  a session: each command reads and writes through the owners, as any command does.
- **What is given up.** Vanilla runs a whole function inside one tick, while
  nothing else moves. Here the groups go on ticking between two commands of a
  function, so a mob may take a step between them. The order of the commands
  is vanilla's, and each command sees all that the ones before it did.

What of a pack is used and what is ignored: the table in VMC-053r3.

Client: the scenarios of the child tickets, in one handoff.

Client run 5, December 24, 2026: its scenes passed on the client.
