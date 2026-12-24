# VMC-097e — Many stands, many maps, a felled forest

Status: Done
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
| Twenty held maps in one owner, median tick (p99) | 2.4 ms (3.5) | 1.9 ms (2.7) |
| One held map at the smallest scale | 0.12 ms | 0.09 ms |
| One held map at the largest scale | 0.18 ms | 0.11 ms |
| 625 oaks felled in one tick, slowest tick | 749 ms | 44 ms |
| 1,000 armour stands at rest, tick | 3.53 ms | 0.15 ms (0.05 without them) |

- **Maps:** a published chunk keeps what each of its columns showed a map, so a column is
  read once until its chunk changes (`map::Seen`), not every sixteenth tick. The 11 ms
  above was an older measurement: in alternating runs on one day the twenty maps already
  took 2.4 ms before this change, so it is worth a fifth to a third, not a factor of six.
- **The forest:** at most 2,048 leaves of a section look at their distance in a tick. Vanilla
  has the same rule for every block at 65,536. The leaves of a fallen forest know that
  they must rot a few seconds later; one tree, or thirty, are as before.
- **Stands:** one whose turn changed nothing and told nothing takes none until something
  changes it or a block in the chunks around it (`Slot::quiet`). A burning one, one that
  rides or is ridden, one in a portal and one beside a boat or shulker keep their turns.
  Where mobs turn within three chunks, the resting ones are there to be seen and hit.
