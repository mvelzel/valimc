# VMC-046f — Jockeys

Status: Awaiting client
Milestone: M5
Depends on: [VMC-044e4](done/VMC-044e4.md) (a mob on a mob),
[VMC-046c1](done/VMC-046c1.md) (the zombie horse's rider), [VMC-046d](VMC-046d.md).

Mobs that spawn on other mobs, and those that climb on them later. VMC-044e4 built
what they need (links, seats, who steers, saves, borders, death); this makes every
pair vanilla 26.3 makes.

- [VMC-046f1](VMC-046f1.md): the pairs that spawn.
- [VMC-046f2](done/VMC-046f2.md): baby piglins that ride hoglins and each other, and riders
  whose mob or mount turns into another.
- [VMC-046f3](VMC-046f3.md): mobs that charge with spears, from a mount or on foot.

## What vanilla has

Every caller of `startRiding` between mobs:

| Rider | Mount | When | Where |
| --- | --- | --- | --- |
| Skeleton | spider | 1 in 100 spiders, any spawn | f1 |
| Baby zombie, husk, drowned, zombie villager, zombified piglin | a chicken within 5 blocks nobody rides | 1 in 20 babies that spawn | f1 |
| The same | a new chicken | 1 in 20 of the others | f1 |
| Zombified piglin with a warped fungus on a stick | strider with a saddle it always drops | 1 in 30 grown striders | f1 |
| Baby strider | strider | 1 in 10 of the others | f1 |
| Drowned with a trident | zombie nautilus | half of the grown ones that spawn by themselves or with a ruin, not in rivers | f1 |
| Husk with an iron spear, and a parched behind it | camel husk | 1 in 10 husks that spawn by themselves where one fits | f1 |
| Zombie with an iron spear | zombie horse | every one that spawns by itself | done, VMC-046c1 |
| Skeleton | skeleton horse | a sprung trap | done, VMC-046c4 |
| Pillager, evoker, vindicator | ravager | raids | done, VMC-044e4 |
| Baby piglin | baby hoglin, or the top of the pile on it, three high | now and then | f2 |
| Whoever rode it, or what it rode | the mob it turns into | any conversion | f2 |

Boats and minecarts pick mobs up by themselves (VMC-046a3, VMC-046b2). `/ride` is
VMC-046a4's. A shulker that gets on something turns to its floor (`Shulker.startRiding`,
f2).

Vanilla makes no hoglin or strider with a piglin at spawn but the one above, and no
nautilus or camel with a rider but the drowned's and the husk's.
