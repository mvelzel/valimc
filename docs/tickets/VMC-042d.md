# VMC-042d — What a mob is heard and seen doing

Status: In progress
Milestone: M5 ([VMC-096](VMC-096.md))
Depends on: every mob family of M5.

The replays compare a mob's own sounds and entity events. What Mojang's server sends
beside those was drawn from the random and then dropped, or never looked at. Client run
6b saw it first: a baby that is fed shows no green sparkles.

## What is missing

Sounds:

- the steps of most animals and monsters (`playStepSound`), and the step sound of the
  block under them for those without one of their own;
- the block a mob or a player lands on (`playBlockFallSound`).

Particles of the server (`ServerLevel.sendParticles`):

- dust of the block where a mob or a player lands after a fall (`checkFallDamage`);
- `AgeableMob`: a fed baby's `happy_villager`, a golden dandelion's `pause_mob_growth`
  and `reset_mob_growth`;
- `MushroomCow`: a flower eaten or refused, and shearing's explosion;
- `Creaking`: the crumbling wood and heart of one torn down;
- `RemoveBlockGoal`: a zombie's egg shards and puffs;
- `Entity.sendBubbleColumnParticles`; `ArmorStand` hits; `Player` sweeps and damage
  indicators, `PowderSnowBlock` flakes and `Wolf` armour are there already, to check.

## Acceptance

- Every `sendParticles` call of 26.3's entities, their goals and behaviours has a row
  here: sent, or the reason it is not.
- The oracles' levels record particles beside sounds, and the replays of mobs compare
  name, place, count, spread and speed; steps are compared for every type.
- A landing player's dust and sound reach the player and those around them.
- No tick workload of [measurements](../performance.md) is more than 10% slower: steps
  and dust of far mobs are sent to nobody.

Client: feed a calf; jump from four blocks onto grass and stone; watch a cow walk and a
zombie fall; shear a mooshroom; stand over a bubble column.
