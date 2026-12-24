# VMC-097e — Many stands, many maps, a felled forest

Status: Planned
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
