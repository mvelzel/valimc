# VMC-043n — What mobs still do not do

Status: Done
Milestone: M5 ([VMC-096](../VMC-096.md))
Depends on: every mob family of M3 to M5.

The gate asks that every living type of 26.3 behaves as vanilla's. Each family was
checked against scenes its ticket chose, and several tickets name behaviour they left
to later, from M3 on. Nothing compares the whole list.

## Scope

1. **A generated list.** An oracle reads what each living type registers after its
   constructor: goals and targets with their priorities, and a brain's activities with
   their behaviours. ValiMC says the same of its families, and a stage compares them. A
   name that is missing has its reason in one table.
2. **Piglins**: crossbows, hunting hoglins, doors in a fight, their inventory, eating and
   putting on what they pick up, anger at a creative player's breaking.
3. **What else the older tickets call a gap**: found closed, or given to a ticket below.

The list holds much more than one ticket's work, so the rest is split:

| Ticket | Holds |
|---|---|
| [043n1](../VMC-043n1.md) | Piglin brutes, zoglins, turning outside the Nether, hoglins that breed |
| [043n2](../VMC-043n2.md) | Villagers who farm, children who play tag |
| [043n3](../VMC-043n3.md) | Illusioners, zombies through a village, dolphins by a boat, small habits |
| [043n4](../VMC-043n4.md) | Leads from mob to mob, the happy ghast's four |

Fishing and cushions need systems M5 does not hold: see the [backlog](../../backlog.md).

## What the list showed

The `mob_list` stage covers 90 mobs, a baby villager and a farmer. Goals, targets,
priorities, flags, sensors, activities, their conditions, and the weights inside a brain's
gates equal vanilla's, but for these:

| Type | Missing | Where |
|---|---|---|
| Piglin brute, zoglin | the whole family | 043n1 |
| Hoglin | `AnimalMakeLove`, idle and in a fight | 043n1 |
| Villager | `HarvestFarmland`, `UseBonemeal`; a farmer's `WorkAtComposter` | 043n2 |
| Baby villager | `PlayTagWithOtherKids` | 043n2 |
| Illusioner | the whole family | 043n3, built |
| Zombie, husk, zombie villager | `MoveThroughVillageGoal` | 043n3, built |
| Dolphin | `FollowPlayerRiddenEntityGoal` | 043n3, built |
| Blaze | `MoveTowardsRestrictionGoal` | never runs: nothing gives a blaze a home |

The table lives in `scripts/check_mob_list.exs`. A reason whose gap is closed fails the
stage too, so it cannot go stale.

The list sees what a type registers, not what its other code does. Those gaps came from the
older tickets. Found closed: a strider's path that starts inside lava, Wither on the mobs a
wither skeleton hits (now with a scene), phantoms and cats.

## What it does

- **Crossbows.** A piglin with one stops eight blocks off, charges, waits a second or two and
  shoots. It backs up from a target closer than five blocks.
- **Hunting.** Adults turn on a hoglin together, dance over it and hunt no more for a while.
  A piglin that hoglins outnumber runs when hit.
- **Loot.** It takes up a better weapon and puts on better armour, gold before all, and drops
  what it had. Gold it loves goes to its inventory, which it saves and drops when it dies. It
  eats a porkchop every ten seconds. A baby takes less.
- **Doors** open for a piglin in a fight.
- **A gold ingot** given by hand is admired.
- **Gold broken** by a creative player is minded as in survival. Nobody attacks a creative
  player, so this shows only with the rule `universalAnger`, against others.
- **Wardens** get off what they ride before they dig.

## Decisions

- One crossbow (`Shooter`) serves pillagers' goal and piglins' behaviour.
- A brain mob hit by another reacts as the hit lands, and changes the brains of others at
  once, as vanilla does. Before, both waited a tick.
- A hoglin's throw of a mob is drawn after the reactions to its hit.
- A target hit before its own turn has its timers as they were before the tick.
- Behaviours of one priority run in the order of vanilla's hash map of activities.
- Path nodes are found by vanilla's hash, in which y and y + 256 are one. Hoglins at an edge
  over the void depend on it.

## Acceptance

- The stage passes with no unexplained difference, for every living type.
- Each behaviour built here has a scene that equals vanilla's tick for tick, or a test
  where a scene cannot show it.
- The tick workloads of [measurements](../../performance.md) are not more than 10% slower.

## Results

- `mob_list`: 90 mobs equal vanilla's but for the 16 entries behind the table above.
- `piglins`: twelve scenes equal vanilla's tick for tick: a crossbow from afar and close by,
  a hunt, a piglin among three hoglins (once at an edge over the void), a wither skeleton, and
  what it wears, eats, admires, a baby takes, a door, and a hit while it admires.
- An ingot by hand, the inventory a dead piglin drops, and gold broken in creative have tests,
  as no scene shows them. A warden that rides has only its entry in the list.
- The other stages of mobs, their spawning, loot, paths and crossings pass.
- Speed, against the commit before: a whole owner's tick takes the same within the spread of
  two runs each (p50 6.7 and 7.0 ms against 6.7 and 7.2 with one player, 10.7 and 10.9 against
  10.9 and 11.0 with eight). Mobs alone cost the same in a village and at night. A mix with
  wolves costs 6% more, since what they bite now has vanilla's cooldown and the fights differ.

## Differences from vanilla

- A piglin that turns outside the Nether waits for 043n1, so it does not drop its inventory
  then.
- A player's or an explosion's hit is answered on the mob's next turn, as before.

## Client scenarios

1. In the Nether, four piglins (two with crossbows, two with golden swords) next to an adult
   hoglin: they hunt it, the crossbows charge and shoot, and they dance when it is dead.
2. A piglin with bare hands beside a golden helmet and a golden sword on the ground: it wears
   the one and holds the other.
3. A gold ingot given by hand: it admires it and throws something back.

Hoglins that breed and a dog's lead on a horse are seen with 043n1 and 043n4.

## Client result

On the unmodified client piglins with crossbows and a sword hunted a hoglin together and
celebrated; one put on an iron helmet and changed it for a golden one; one took an ingot
from the hand and threw something back.
