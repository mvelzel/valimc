# VMC-097c — Mobs across a section's border

Status: Planned
Milestone: M6
Depends on: [VMC-030](done/VMC-030.md).

A group holds up to 8 × 8 sections, and some looks for others stop at a mob's own one.

- Bees, frogs, a wither's heads, a warden's suspects and cubes that push see what is in
  the sections around, as vanilla's box does.
- An owner in another group is not away: wolves and cats come to it.
- A spear's charge also hits boats, minecarts and mobs of the next section.
- Two happy ghasts with riders do not pass through each other.

Acceptance:

- Each scene laid over a border gives what the same scene inside a section gives, tick by
  tick (`mob_crossing`).
- The raid and mob workloads of [measurements](../performance.md) do not get slower by
  more than 5%.
