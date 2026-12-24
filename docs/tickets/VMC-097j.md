# VMC-097j — Mobs and blocks that skip a rule

Status: Planned
Milestone: M6
Depends on: [VMC-030](done/VMC-030.md).

Found by the same audit as [097i](VMC-097i.md).

**Mobs**
- A zombie hurt on hard may call another (`Zombie.hurtServer`).
- A chunk where players stay gets harder (`ServerLevel.getCurrentDifficultyAt`); its
  inhabited time is saved and goes to and from vanilla worlds.
- Zombies, drowned and skeletons hunt only baby turtles on land.
- A creeper with effects leaves their cloud; a mob's crossbow shoots a rocket; goats ram
  armour stands.

**Blocks**
- A bed is placed over a section's border.
- A wet sponge dries in the Nether.
- A crop in the dark breaks when a neighbour changes.
- What the End's arrival platform replaces drops; a shulker box's lid takes ten ticks to
  close.

**To look at first**, each fixed if it differs: a comparator at an unopened loot chest;
support of vines, corals, dripstone, chorus and mossy carpets; shelves in a row over a
border; items and TNT sliding along honey; items where a portal opens; mobs with Frost
Walker; the anger of bees and what villagers saw over a border; baby zombies and piglins
finding a mount over one; a burning boat's sound; a cat on a chest and copper golems;
placing renamed ender chests, pots and hives.

Acceptance:

- Mob behaviour in the stages of its mobs, blocks in theirs or over a connection.
- Each point to look at has its answer here.

Client: a bed over a border, a sponge in the Nether.
