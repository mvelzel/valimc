# VMC-043i — Foxes, pandas and polar bears

Status: Done
Milestone: M5 mobs of the peaceful world (VMC-096)
Depends on: VMC-043g (neutral anger, hunting), VMC-043h (shared goals).

Before, foxes, pandas and polar bears were the plain mobs `/summon` gives. Now
all three spawn, think, breed, fight, carry and drop as vanilla's do.

Acceptance:

- A fox is red or a snow fox by its biome. It flees players, wild wolves and
  polar bears, stalks chickens and rabbits, crouches and pounces, gets stuck
  head first in snow, sleeps by day in the shade, sits and looks about, picks
  ripe berries, carries one item in its mouth, eats it, and drops it when it
  dies. A fox bred by a player trusts that player and defends them.
- A panda has two genes, which make its personality (lazy, worried, playful,
  aggressive, weak, brown or none). It sits and eats bamboo and cake, lies on
  its back, rolls, sneezes (cubs, sometimes a slime ball), hides from thunder,
  and only breeds with bamboo within reach, inheriting its parents' genes.
- A polar bear is neutral: it fights back, and attacks players that come near
  its cubs; it rears and warns before it strikes, hunts foxes and swims fast.
- Each has vanilla's attributes, goals, spawn rules and packs, babies, loot,
  sounds, entity data, save names, spawn egg, and Anvil export and import as a
  live mob.
- A world without them ticks as fast as before (`bench/mob_section.exs`).

Decisions:

- A fox's flags, whom it trusts and a panda's genes, counters and moods are the
  mob's family data, which the client's entity data, the saves and the Anvil files
  read. What only a mind knows (hunger, how low it crouches, a roll's push) stays
  in the mind and starts again after a load, as in vanilla.
- A fox gets its prey when it spawns or loads, so a kit hunts nothing until it was
  loaded once. That is vanilla's.
- The fox's own controls (`look`, `move`, `jump`) are gates on the shared ones.
  What other mobs share is a module of its own: `goals/stroll_through_village.rs`,
  `control/jump.rs`, `animals/anger.rs` (the wolf's anger, now the polar bear's
  too) and `ai/consume.rs` for what is eaten out of a mouth.
- A fox takes a bush's berries itself (`Effect::PickBerries` tells the section the
  new state). Glow berries come off as by a player's hand, through the section's
  `Uses.harvest/5`.
- A panda's personality is not stored: its two genes give it, with the attributes
  a weak or a lazy one has.
- Packs: a fox pack shares its variant, and foxes and pandas after the first two
  may be babies (`ai/spawn_group.rs`).
- Dolphins pick items up now. They had the goal and not the leave.

Differences from vanilla:

- A cub's genes, and its other parent's pick among its own, come from one random of
  the cub's. The chances are vanilla's; the other parent's random draws once less.
- A fox's first wait before it may sleep comes from another random.
- Chorus fruit does not move the fox that eats it, and suspicious stew gives it no
  effect.
- A kit trusts who fed its parents, also when that player has left.
- Whoever hurt a player a fox trusts is taken to have fought before.
- A villager asleep still keeps a fox awake, and mobs still push one that sleeps.
- A bite is heard with the strike, not after it.

Reference: 26.3 `Fox`, `Panda`, `PolarBear`, `StrollThroughVillageGoal`,
`FleeSunGoal`, `JumpGoal`, `CaveVines.use`, `SweetBerryBushBlock`.

Checks: stage `animals` replays the three tick by tick (stalking, pouncing, snow,
fish and turtles, berries, food in the mouth, sleep and shelter, trust and
defence, villages; every personality of a panda, bamboo, thunder, blows, breeding
with and without bamboo; bears with cubs, blows, foxes and water), their breeding,
spawns and drops. Stage `tame` compares hands, hits and packs of each,
`spawn_eggs` their entity data, components and babies, `loot` their tables,
`combat` their hurt facts. `fox_region_test` plays a kit's trust and the glow
berries through a section, `anvil_entity_test` export and import.

`bench/mob_section.exs`, 200 mobs over 400 ticks, 10 rounds taking turns between
043h and this slice on a busy host. Every round ends in the same state. Median
tick of the best round, and the median of the rounds' ratios:

| Scene | Before | After | Ratio |
| --- | --- | --- | --- |
| herd | 794 µs | 810 µs | 1.00 |
| mixed | 1152 µs | 1147 µs | 0.99 |

Client, with the M5 handoff:

1. In a taiga by night: foxes flee when you walk up, not when you sneak. One stalks
   a chicken, crouches, wiggles and pounces; in snow it may land head first.
2. By day a fox sleeps under a tree and wakes when you come near.
3. Throw food to a fox: it carries it, eats it later, and drops it when it dies.
4. A fox picks sweet berries and glow berries.
5. Feed two foxes berries. The kit trusts you, and attacks what hurts you.
6. A snowy taiga's foxes are white. Use a fox egg on a fox.
7. In a bamboo jungle: a panda sits and eats bamboo, follows it in your hand, and
   takes it from you.
8. Eggs until each personality showed: a lazy one on its back, a playful one
   rolling, a worried one shaking in a thunderstorm, an aggressive one fighting on,
   a weak one sneezing, a brown one.
9. Two pandas fed with bamboo near breed; without it they shake their heads.
10. Go near a polar bear's cub: she rears, growls and strikes. Alone she lets you be
    until struck. She swims as fast as you.

In the client (M5 run 2, 24 December): seen: snow fox, a fox with its catch in its mouth, foxes
asleep, the six panda faces, a lazy one on its back, a rolling cub, a bear that strikes for its
cub. A fox killed its chicken, but the leap itself, a panda's meal and the bear on its hind legs
were not caught on a picture.
