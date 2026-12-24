# VMC-097e — Many stands, many maps, a felled forest

Status: In progress
Milestone: M6
Depends on: –

Three workloads that cost more than they should, measured in M5: 1,000 armour stands cost
3.8 ms a tick, twenty held maps in one owner 11 ms, and felling 600 oaks in one tick makes
about seven slow ticks while their leaves decay.

Acceptance:

- Matched before and after measurements under `MIX_ENV=bench`; a change stays only if they
  show it.
- Targets: stands that stand still cost nothing measurable; twenty maps under 4 ms; no
  tick over 50 ms after the forest.

Results so far:

| Workload | Before | After |
|---|---|---|
| Twenty held maps in one owner, median tick | 11 ms | 1.9 ms |
| One held map | 0.6 ms | 0.2 ms |
| 625 oaks felled in one tick, slowest tick | 749 ms | 44 ms |

- **Maps:** a published chunk keeps what each of its columns showed a map, so a column is
  read once until its chunk changes (`map::Seen`), not every sixteenth tick.
- **The forest:** at most 2,048 leaves of a section look at their distance in a tick. Vanilla
  has the same rule for every block at 65,536. The leaves of a fallen forest know that
  they must rot a few seconds later; one tree, or thirty, are as before.

Left: armour stands at rest, which still take 4.1 ms a tick for a thousand.
