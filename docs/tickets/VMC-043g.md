# VMC-043g — Tamed animals and wolves

Status: Awaiting client
Milestone: M5 mobs of the peaceful world (VMC-096)
Depends on: VMC-043c (farm animals), VMC-043f (spawn eggs, entity data).

Before, no animal could belong to a player, and a wolf was the plain mob
`/summon` gives. Now `TamableAnimal` is a base in the Rust mob code
(`animals/tamable.rs`) that any animal can take, and the wolf is the first on it.

Scope limits: cats keep their stray behaviour, and parrots, foxes and horses are
not made here; they take the base in 043h, 043i and 046c. Llamas have no family
yet, so a wolf reads their strength as 0 until 046c gives them one.

Acceptance:

- A tamable keeps its owner (by uuid), its tame flag, its sitting pose and its
  order to sit through saving, chunk moves, export and import.
- It sits when ordered or when its owner is not there, follows its owner beyond
  10 blocks, and teleports beside an owner 12 or more blocks away.
- It turns on what hurt its owner and on what its owner hurt, never on its owner
  or on another tame animal, and its owner reads how it died.
- A wolf is tamed with bones, wears a dyed collar, eats meat to heal, breeds with
  another tame wolf, begs, grows angry with its pack, hunts, and shakes itself
  dry.
- Wolf armour takes its wearer's damage, cracks, breaks, is repaired with
  scutes and sheared off by the owner.
- Wild wolves spawn in packs of one variant by biome, each with a random sound
  variant.

Decisions:

- `animals/tamable.rs` holds what any tame animal shares: its data and save
  names, its owner here, away (dead or spectating) or missing, the teleport, the
  goals (sit when ordered, follow, avenge the owner's hurt, join the owner's
  fight, hunt while wild) and what it takes for an ally. A species adds its
  taming, food, side effects and targets (`animals/wolf.rs`).
- An untamed animal pays nothing: every tame goal asks a flag of its data before
  it looks at anything else.
- Whom a player fights is kept by its session (`Player.Fights`) and shown to its
  group's mobs with what they already sense of it. It is not saved.
- The owner's death message leaves with the mob's death (`mourner`) and
  `World.Mourning` tells it to the owner wherever that player is online.
- A pack's variant comes from its first wolf's biome, given with the pack when
  the group finishes its spawns; a wolf made alone reads its own.
- A tame animal is its owner's ally: mobs' targeting, a player's sweep and a
  mace's smash ask that (`Scoreboard.Allies`), with the owner's team where the
  animal has none.
- `Entity.EntityTag` has the shared names of a tamable and of an angry mob.
  Anvil export and import read and write a wolf through it, the first mob they
  do; a species joins by its type in `Anvil.Entity`. A wolf with something
  ValiMC cannot hold (a passenger, a tag, a variant it does not know) stays a
  preserved compound, as every other vanilla mob does.
- A wolf stored before this ticket has no data; it loads as a wild, pale one.
- Shared rules this corrected for other animals: a burning animal panics toward
  water, damage of any kind ends an animal's love, a cat's leap drops tiny
  motion first, and food that leaves a bowl or bucket leaves none in creative.

Differences from vanilla:

- An owner in another group of the same dimension counts as missing, so a
  standing wolf sits until its owner's group is its own again. A wolf fights only
  targets its own section senses.
- A dead owner counts as away: its wolves wait and do not follow the body.
- The owner's team reaches fights only: pushes, explosions, projectiles and the
  colour of a name use the animal's own team.
- Llamas have no family yet, so their strength reads as 0: a wild wolf still
  flees one, but less often than vanilla's.
- Damage that goes past a wolf's armour but not past armour in general (thorns)
  does not wear that armour.
- A tame wolf with no owner in its data keeps its credit for a player's hit.
- Being wet or halfway through a shake is forgotten when a wolf moves to another
  section or is saved.
- A teleport beside the owner looks at blocks, not at entities in the way.
- Unbreaking on wolf armour draws from the wolf's random, not the level's.
- The death message has the killer and a named weapon, not the variants for falls
  and for escaping someone; players' messages have the same limit.
- Only the wolf armour item is body armour; an `equippable` component on another
  item is not read, and a dispenser does not dress a wolf.

Reference: 26.3 `TamableAnimal`, `OwnableEntity`, `NeutralMob`, `Wolf`,
`WolfVariants`, `WolfSoundVariants`, `Crackiness`, `SitWhenOrderedToGoal`,
`FollowOwnerGoal`, `OwnerHurtByTargetGoal`, `OwnerHurtTargetGoal`,
`NonTameRandomTargetGoal`, `BegGoal`, `HurtByTargetGoal`, `LeapAtTargetGoal`,
`ResetUniversalAngerTargetGoal`, `Entity.isAlliedTo`.

Checks: stage `wolves` (`WolfOracle`) compares hands on wolves (taming, food,
dye, armour, repair, shears, sitting), hits (armour, cracks, anger) and packs.
Stage `animals` replays wolves tick by tick (following, teleporting, sitting,
owners' fights, begging, anger, hunting, shaking) and their breeding, spawns by
biome and drops. Stage `spawn_eggs` loads and saves their entity data and
components. `wolf_connection_test` plays taming, a tame pup, an owner's fight and
the death message through a connection; `anvil_entity_test` the export and
import; `natural_spawning_test` a pack's variant in a live section;
`native_mob_record_test` the wolves stored before.

Client, with the M5 handoff:

1. Tame a wolf with bones; hearts, collar, sitting; dye the collar.
2. Walk 10 and 30 blocks away from a standing and a sitting wolf.
3. Hit a sheep and be hit by a zombie with two wolves; hit your own wolf with a
   sweeping sword beside a zombie.
4. Put wolf armour on, let it crack, repair it with scutes, shear it off.
5. Feed two tame wolves; the pup is yours. Hold meat near them: they beg.
6. Hit a wild wolf in a pack; the pack turns angry. Leave water: it shakes.
7. Wolves in a forest, a taiga and a savanna look different.
8. Let a named wolf die, and read its death message.
