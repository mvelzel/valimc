# VMC-046b — Rails and minecarts

Status: Done
Milestone: M5
Depends on: [VMC-046a](VMC-046a.md) (riding, vehicles that leave with their player).

Rails lay themselves, bend and carry power; every minecart runs on them, carries
players and mobs, pushes and is pushed, and does what its type does.

Slices, each landed on its own:

- [VMC-046b1](VMC-046b1.md): rails as blocks.
- [VMC-046b2](VMC-046b2.md): minecarts: motion, riding, placing, breaking, detector
  rails, saving; the chest and furnace minecarts.
- [VMC-046b3](VMC-046b3.md): the hopper, TNT, spawner and command block minecarts.

Scope limits: the experimental `minecart_improvements` movement is off in a vanilla
world unless its data pack is chosen, and ValiMC has no such choice; only the old
movement is made.

Acceptance, over all slices:

- Rails and minecarts behave as vanilla's in the oracle, tick by tick.
- A minecart, its riders and its contents survive a restart, a crash, a border, a
  merge and split, and an export and import.
- A world without minecarts ticks at the same cost.

Reference: 26.3 `BaseRailBlock`, `RailState`, `vehicle.minecart.*`.

Checks: each slice's. Client: one run laid the rails, drove every kind of minecart,
opened, filled, fired, blew up and picked them, and came back seated after a restart
of the server; all of it looks right.
