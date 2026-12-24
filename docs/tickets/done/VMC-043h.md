# VMC-043h — Tamed cats, ocelots and parrots

Status: Done
Milestone: M5 mobs of the peaceful world (VMC-096)
Depends on: VMC-043g (taming, owners, sitting, following), VMC-044a3 (stray cats).

Before, a cat took fish and never became tame, and ocelots and parrots were the
plain mobs `/summon` gives. Now all three are vanilla's: the cat and the
parrot take the tame base of 043g, the ocelot trusts a player, and a parrot
rides on its owner's shoulders.

Acceptance:

- A stray cat is tamed with cod or salmon one time in three; its owner dyes its
  collar, heals it, makes it sit and breeds it. It follows its owner, sits on
  chests, lit furnaces and bed feet, lies on beds, lies down beside its
  sleeping owner and leaves a morning gift.
- Creepers and phantoms keep away from cats, creepers from ocelots too.
- An ocelot flees players until it trusts one with fish, hunts chickens and baby
  turtles, breeds, and spawns in jungles on grass and leaves.
- A parrot is tamed with seeds one time in ten, flies, sits when told, follows
  its owner, imitates monsters near it, dies of a cookie, and never breeds.
- A tame parrot lands on its owner's shoulder, is seen there by every client, is
  saved with the player, and becomes the same mob again when it gets off: by a
  fall, water, sleep, a hurt or death. It is never in both places and never in
  neither.
- Each has vanilla's attributes, goals, spawn rules, loot, sounds, entity data,
  save names, spawn egg, and Anvil export and import as a live mob.
- A world without them ticks as fast as before (`bench/mob_section.exs`).

Decisions:

- The cat and the parrot are on `animals/tamable.rs`; the ocelot is a plain
  animal with a trust flag. What the three share with others is a module of its
  own: `ai/teleport.rs`, `goals/move_to_block.rs`, `goals/follow_mob.rs`,
  `control/flying.rs` and the kernel's flyer travel, which bees and allays will
  use too.
- A parrot that touches its owner asks to sit down (`Effect::Perch`); the owner's
  session takes it from its section (`Player.Shoulders`, `Region.take_parrot`).
  Section and session are in one group, so the parrot leaves one and enters the
  other in one callback and one durable record. If the way back is refused (a
  section not loaded, a plan running), it stays on the shoulder and tries again
  the next tick.
- A shoulder's parrot is the mob's own record in the player's file, one keyed
  record per side, so a file without any is unchanged. Its variant alone reaches
  clients.
- What a player's section reads of its shoulders is two flags beside what mobs
  already sense of a player; only a tame parrot looks at them.
- A morning gift is rolled from its loot table by the section, at the chance the
  day timeline gives (`AnimalFacts.cat_gift/1`, from the oracle).
- Hurt and death sounds, experience and loot of these animals, and of 043i's, come
  from the generated combat facts and loot tables. The wolf was missing there: it
  gave no experience and no hurt sound of its own.
- Shared rules this corrected for every mob: a step sounds by the block that holds
  the mob up, not the one under its centre. A spawn egg's wolf is replayed now.

Differences from vanilla:

- An owner in another group of the same dimension counts as missing (043g).
- The order of the sounds a parrot picks from is by type id, where vanilla's is
  its map's.
- Dancing beside a jukebox is the client's alone, as in vanilla: the server sends
  nothing for it.
- A parrot whose section does not take it back stays on the shoulder.
- A wild wolf loaded with more health than it may have is cut to it at once, not
  on its first tick.

Reference: 26.3 `Cat`, `Ocelot`, `Parrot`, `ShoulderRidingEntity`,
`CatLieOnBlockGoal`, `CatSitOnBlockGoal`, `MoveToBlockGoal`,
`LandOnOwnersShoulderGoal`, `FollowMobGoal`, `WaterAvoidingRandomFlyingGoal`,
`FlyingMoveControl`, `FlyingPathNavigation`, `HoverRandomPos`,
`AirAndWaterRandomPos`, `Player.handleShoulderEntities`,
`ServerPlayer.setEntityOnShoulder`, `Timelines` (cat gift chance).

Checks: stage `animals` replays cats, ocelots and parrots tick by tick (following,
sitting, beds, blocks, gifts, hunting, fleeing, flight, following mobs,
imitation), their breeding, spawns and drops. Stage `tame` compares hands
(taming, food, dye, cookie, sitting), hits and packs. `spawn_eggs` loads and
saves their entity data and components, `loot` their tables, `combat` their hurt
facts. `pets_connection_test` plays a parrot onto its owner's shoulder, through a
save and a login, off it by a hurt, and its death by a cookie; `player_state_test`
the shoulder records; `anvil_entity_test` export and import;
`native_mob_record_test` the cats stored before.

`bench/mob_section.exs`, 200 mobs over 400 ticks, 13 rounds taking turns between
main and this slice on a busy host. Every round ends in the same state. Median
tick of the best round, and the median of the rounds' ratios:

| Scene | Before | After | Ratio |
| --- | --- | --- | --- |
| herd | 800 µs | 802 µs | 1.00 |
| mixed | 1153 µs | 1113 µs | 0.99 |

Client, with the M5 handoff:

1. Tame a cat with cod; hearts, collar, sitting; dye the collar.
2. Sleep beside the cat: it lies down on the bed, and some mornings leaves a gift.
3. A standing cat sits on a chest and a lit furnace, and keeps the chest shut.
4. A creeper and a phantom keep away from a cat.
5. Hold fish still beside an ocelot until it trusts you; it no longer flees.
6. Tame a parrot with seeds. It flies after you, and dances beside a jukebox.
7. Stand still: the parrot sits on your shoulder; a second takes the other. See
   both from another client. Jump down: they get off.
8. Log out with a parrot on the shoulder and come back; die with one.
9. Give a parrot a cookie.
10. Parrots near a zombie imitate it.

In the client (M5 run 2, 24 December): seen: a cat on a chest that then stays shut, a creeper
keeping off a cat, parrots on both shoulders that fly off on landing and are there again after a
new login. The dance beside a jukebox, the client's own, comes with the next run.
