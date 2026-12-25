# VMC-097j — Mobs and blocks that skip a rule

Status: Done
Milestone: M6
Depends on: [VMC-030](VMC-030.md).

Found by the same audit as [097i](VMC-097i.md).

**Mobs**
- A zombie hurt on hard may call another (`Zombie.hurtServer`).
- A chunk where players stay gets harder (`ServerLevel.getCurrentDifficultyAt`); its
  inhabited time is saved and goes to and from vanilla worlds.
- Zombies, drowned and skeletons hunt only baby turtles on land.
- A creeper with effects leaves their cloud; goats ram armour stands. (A mob's crossbow
  that shoots a rocket went to another slice.)

**Blocks**
- A bed is placed over a section's border.
- A wet sponge dries in the Nether.
- A crop in the dark breaks when a neighbour changes.
- What the End's arrival platform replaces drops; a shulker box's lid takes ten ticks to
  close.

**Looked at first**, with each answer:

| Point | Answer |
|---|---|
| A comparator at an unopened loot chest | Differed: vanilla's look rolls the table. Fixed. |
| Support of vines, corals, dripstone, chorus, mossy carpets | Vines, chorus and carpets were right. Coral fans, coral plants and speleothems asked too little of the block that holds them. Fixed, and the stage now covers every one of these neighbourhoods. |
| Shelves in a row over a border | Differed: a row ended at the border. Fixed. |
| Items and TNT along honey | Differed, and so did every other block that acts on what touches it (webs, slime, soul sand, columns, berries) for items, orbs, TNT and falling blocks. Fixed for all. |
| Items where a portal opens | A resting item woke and went, but of several only the first: the others fell asleep while they waited. Fixed. |
| Mobs with Frost Walker | Differed: only players froze water. Fixed for every mob and armour stand. |
| Bees' anger, what villagers saw, zombies and piglins looking for a mount, over a border | One cause: a mob senses and changes only the mobs of its own section. [097c](VMC-097c.md) closed it for all. |
| A burning boat's sound | Differed: nothing hissed or sizzled. Fixed for boats, minecarts, items and orbs. |
| A cat on a chest and copper golems | Differed: the golem opened it. Fixed. |
| Renamed ender chests, pots and hives | Hives were right. An ender chest and a pot lost the name, which nothing shows but a pick with data and the saved world. Fixed for every component a container keeps and nothing reads; a container of a vanilla world that has some is now a container here too. |

Acceptance:

- Mob behaviour in the stages of its mobs, blocks in theirs or over a connection.
- Each point looked at has its answer here.

## Seen in the client

A bed over a border is placed, slept in and broken whole ([097l](VMC-097l.md) cured its half
that stayed drawn); a wet sponge steams and dries in the Nether.

## Decisions

- A zombie's call waits in its section and is answered by the group's next spawning tick,
  which can place a mob anywhere in the group; at most eight wait.
- Inhabited time counts per chunk in its owner and is written with the chunk at a
  checkpoint, never by itself: a crash loses at most the last few minutes of it.
- What a block does to an item, orb, TNT or falling block is one kernel
  (`physics/passage.rs`), used by all of them as by boats and carts.
- A bed over a border is one transaction of both owners, as a door's halves are.
- Unread components ride with a container's name and lock, so one place saves, copies and
  exports all three.

## Differences left

- A zombie calls only while a player who is no spectator is in its group's dimension; a
  zombified piglin makes no extra random draw for it.
- The difficulty a lightning rod asks for outside its group counts no inhabited time.
- A shulker box has no collision while its lid moves, and pushes nobody.
- A loot chest is rolled when a rule runs beside a comparator that faces it, not when the
  comparator itself looks; an unopened chest minecart on a detector rail reads empty.
- A shelf of the next section that never held anything joins the row from its next use on.
- An item that fell far lands on powder snow in vanilla and sinks in here. Items and TNT
  in an open bubble column send no particles; TNT and falling blocks do not look burning.
- The End's platform breaks all it replaces first and then builds, not block by block.
- Soul Speed does nothing on mobs. A player's Frost Walker does not run on a landing
  within the same block.
- A minecart broken by an explosion in lava does not sizzle.
