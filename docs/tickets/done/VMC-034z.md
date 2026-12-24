# VMC-034z — The rest of the dispenser, and spectral arrows

Status: Done
Milestone: M6
Depends on: VMC-034s (respawn anchor), VMC-034t (brushes), VMC-049a (dispensers), VMC-037o (projectiles)

## What and why

A dispenser keeps what ValiMC cannot use: shulker boxes, spectral arrows, powder snow
buckets, glowstone and water bottles. Farms and shulker loaders need them. Spectral
arrows have no body at all, so no bow, crossbow or mob shoots them either.

Every item of the registry must do in a dispenser what it does in vanilla's. Spectral
arrows must fly, hit, stick, save and come back to the hand as arrows do, and make
what they hit glow.

## Acceptance

- Oracle stage `dispensers`: a real `DispenserBlock` with its block entity uses one of
  every registered item before air, and shulker boxes, powder snow, glowstone, water and
  other potions along every side, before blocks that take them, give way or do neither,
  with and without room for what is left over. A dispenser of a live section leaves the
  same blocks, slots, contents and entities and tells the same sounds, particles, level
  and game events. An item registered for a behaviour ValiMC does not have fails the build.
- The same stage compares what each arrow flies as, its saved data and what a spectral one
  gives the one it hurts.
- Region tests: a shulker box set over a section line with its contents, kept through a
  crash, and not where somebody stands; a skeleton's spectral arrow makes its target glow;
  a pillager shoots rockets. A connection test: a player shoots a spectral arrow, sees it
  as one and picks it up again.
- A spectral arrow survives a crash, a restart, a merge and a split, and is read from and
  written to vanilla worlds.

## Design

- `Blocks.Dispensing.change/5` says what such an item makes of the block in front, as a
  value: the new state, its sound and event, and what it leaves. `Section.Machines` makes
  that one edit, over a section border too, and gives a placed box what its item holds.
- `minecraft:spectral_arrow` is an arrow in all but its entity data (no colour), its item
  and its `Duration`. `Projectile.effects/1` gives what either kind does to what it hurts,
  `Projectile.arrow_of/1` which of them an item flies as, for players, mobs and dispensers.
- Mobs shoot the arrow they hold in the other hand (`Monster.getProjectile`).

## Decisions

- The comparison runs our own dispenser in a live section, not a table of what is
  expected. It found three differences, now closed: a chest before no animal drops, a
  glass bottle that finds nothing sounds as a failure, and an anchor's charge told its
  game event twice.
- Mobs' crossbows shoot the firework rockets the native side already loaded.
- Arrows in vanilla worlds, spectral and ordinary, are read and written now; before, they
  were kept as they were and ValiMC's own were not exported.

## Differences from vanilla

- Spawn eggs, TNT, wither skeleton skulls and the buckets that pour need a whole server in
  vanilla's own code: the stage knows them by their behaviour's class, and their outcome is
  tested by region tests.
- An arrow read from a vanilla world remembers who shot it only for an export: nobody is
  blamed for what it still hits.
- Tridents and other projectiles in vanilla worlds are still kept as they are, and those in
  flight here are not exported.
- Armour is not put on players in front of a dispenser yet: it drops.

## Client scenarios

1. A dispenser with a filled, named shulker box: it stands in front, opening away from the
   dispenser (up on a floor), with its contents and name. Stand in front: it only clicks.
2. Glowstone before a respawn anchor: it lights by a step and sounds, up to four; the fifth
   stays. A water bottle before dirt: mud, splashes and an empty bottle. A powder snow
   bucket before air: powder snow and a bucket.
3. A spectral arrow from a dispenser, a bow and a crossbow: it trails sparks, a mob it hits
   is outlined for ten seconds, and one in the ground is picked up again.
4. A skeleton given spectral arrows in its other hand makes the player glow.

## Reference

`DispenseItemBehavior.bootStrap`, `DispenserBlock`, `ShulkerBoxDispenseBehavior`,
`SolidBucketItem`, `RespawnAnchorBlock.charge`, `SpectralArrow`, `SpectralArrowItem`,
`Monster.getProjectile`, `CrossbowItem.createProjectile` of 26.3.

## Checks

`check_vanilla.py --only dispensers`, the tests above and the full suite.

In the client (M6 run 1, 24 December): the shulker box with its name and contents, the anchor charged, mud, powder snow, spectral arrows from hand and skeleton. PASS; which way the box opened was not clear in the pictures.
