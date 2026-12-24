# VMC-043n — What mobs still do not do

Status: In progress
Milestone: M5 ([VMC-096](VMC-096.md))
Depends on: every mob family of M3 to M5.

The gate asks that every living type of 26.3 behaves as vanilla's. Each family was
checked against scenes its ticket chose, and several tickets name behaviour they left
to later, from M3 on. Nothing compares the whole list.

## Scope

1. **A generated list.** An oracle reads what each living type registers after its
   constructor: goals and targets with their priorities, and a brain's activities with
   their behaviours. ValiMC says the same of its families, and a stage compares them. A
   name that is missing has its reason in one table, or is built here.
2. **Known gaps** of older tickets, each to build or to find closed:
   - piglins: crossbows (`CrossbowAttack`, `BackUpIfTooClose`), hunting hoglins, doors in
     a fight, their inventory, eating and putting on what they pick up, anger at a
     creative player's breaking;
   - hoglins breeding with crimson fungus; hoglins and piglins outside the Nether;
   - a strider's path that starts inside a lava column; Wither from a wither skeleton on
     the mobs it hits;
   - leads tied from one mob to another, and the happy ghast's four leads;
   - what the parent tickets of [043b](done/VMC-043b.md), [043c](done/VMC-043c.md),
     [043d](done/VMC-043d.md), [043e](done/VMC-043e.md) and
     [044](done/VMC-044a.md) call a gap.
3. Behaviour that needs a system M5 does not hold (fishing, cushions) goes to the
   [backlog](../backlog.md) with its reason.

## Acceptance

- The stage passes with no unexplained difference, for every living type.
- Each behaviour built here has a scene that equals vanilla's tick for tick, or a test
  where a scene cannot show it.
- The tick workloads of [measurements](../performance.md) are not more than 10% slower.

Client: a group of piglins with crossbows and swords hunting a hoglin; hoglins bred with
crimson fungus; a dog's lead tied to a horse.
