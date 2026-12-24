# VMC-051c — Paintings, frames, armour stands and displays

Status: Done
Milestone: M5
Depends on: VMC-043f (entity items, entity data), VMC-046a1 (entities that are not
mobs, saved and exported), VMC-005d (picking), VMC-048a (comparators).

Before: none of these entities is modelled. An end city's item frame stands there
without its elytra, and an imported world keeps its paintings and frames only for
export.

After: what a builder hangs, stands or summons works as in vanilla.

Slices:

| Slice | Holds |
|---|---|
| [051c1](VMC-051c1.md) | Paintings, item frames and glow item frames |
| [051c2](VMC-051c2.md) | Armour stands |
| [051c3](VMC-051c3.md) | Block, item and text displays, interactions and markers |

Design shared by the slices:

- Most of these entities do nothing until someone acts on them, and a map room or a
  build holds hundreds. They are *still* entities (`Valimc.Entity.Body.still?/1`):
  the store files them in the chunk index apart from the entities that tick
  (`Valimc.Entity.Spatial`), and tracking looks at one only when its view changed. A
  section full of them ticks like an empty one.
- An armour stand falls and is pushed, so it is a family of the native mob section,
  one without a mind.

Out of scope: mannequins, cushions, maps in frames (VMC-051d).

In the client (M5 runs 3 and 4, 24 December), seen: see its parts.
