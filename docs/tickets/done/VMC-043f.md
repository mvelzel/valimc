# VMC-043f — Spawn eggs

Status: Done
Milestone: M5 mobs of the peaceful world (VMC-096)
Depends on: VMC-043a (summoned bodies), VMC-043e8 (buckets), VMC-049a (dispensers).

Before, a spawn egg did nothing: a player's click and a dispenser both kept it.
Now every spawn egg makes its mob the way `SpawnEggItem` does: on a block, on a
fluid, on a spawner, on a mob of its own type and from a dispenser. `/summon`,
eggs and dispensers share one path, `Valimc.Entity.Creation`.

Scope limits: a type without a family of its own (a horse, a fox) comes as the
plain mob `/summon` gives today, and such a mob gets no baby from its egg. The
two golems `/summon` refuses (snow and copper) have no body yet, so their eggs
do nothing and stay. A trial spawner has no behaviour in ValiMC, so an egg does
not set it.

Acceptance:

- The type comes from the item's `entity_data` component, not from the item, and
  a peaceful world refuses what `/summon` refuses.
- On a block the mob stands in the clicked cell if that has no collision shape,
  else beside the clicked face, lowered onto what is below it as
  `EntityType.getYOffset` does; on a fluid it stands in the source looked at.
- It faces a random way, finishes its spawn (`finalizeSpawn`) for the egg's or
  the dispenser's reason, then takes the item's components (name, custom data,
  variants) and its entity data, and makes its ambient sound.
- A used egg is taken unless the player has infinite materials.
- The pick button on a mob finds its egg in the inventory, or in creative gives
  one.
- On a mob of its own type it makes a baby with the parent's
  `getBreedOffspring`; where that gives none the click goes on to the mob.
- Spawner and mob changes commit with the player's stack in the group's frame.

Decisions:

- What an item gives its mob is a patch on the mob's record (`Entity.EntityTag`
  reads it, `mobs/patch.rs` applies it). A mob finishes its spawn on its first
  tick, where its biome and the level's random are; the patch waits with it,
  is saved with it, and applies right after, so vanilla's order holds.
- `EntityTag` holds one table of NBT names per family. `/summon`'s data and an
  egg's are read by it, and `write/1` gives the same names back, which the
  export of mobs will use. `/summon` refuses data no field models; an egg's mob
  keeps it as preserved data.
- Loading a mob counted its maximum health without modifiers, so a leader
  zombie lost its extra health at every load. Both sides now count them.
- An egg on a spawner changes its spawn data only; its countdown runs on
  (`SpawnInputs` tells spawners apart without their spawn data).

Differences from vanilla:

- Name, variants and entity data show one tick after the mob does.
- Entities that collide (boats, shulkers) are not a floor for the mob.
- `Pos` and `Passengers` in an egg's entity data are ignored.
- A spawner given entity data keeps it but spawns the plain type; its potentials
  are drawn only when an egg finds no spawn data.
- A phantom's `size` changes its size, not its attack damage, when it comes
  from entity data.
- A spawner cannot be placed by hand yet, so only generated, imported and
  `/place`d ones take an egg.
- The pick button gives eggs of mobs only, nothing for blocks or other entities.

Reference: 26.3 `SpawnEggItem`, `SpawnEggItemBehavior`, `EntityType.spawn`,
`create`, `getYOffset` and `updateCustomEntityTag`, `Entity.applyComponentsFromItemStack`,
`Mob.checkAndHandleImportantInteractions`, `BaseSpawner.setEntityId` and
`setEntityData`, `ServerGamePacketListenerImpl.handlePickItemFromEntity`, and the
`addAdditionalSaveData` of every type with a family.

Checks: stage `spawn_eggs` (`SpawnEggOracle`) loads entity data into every egg's
type and applies every variant component, and compares what vanilla saves
after; it compares where bodies of five sizes stand on 17 blocks over 17
others, and the baby each type's egg makes. `spawn_egg_connection_test` plays
the uses through a connection, `hopper_region_test` the dispenser.

Client: spawn eggs on the ground, a wall, a slab, water, a spawner and a grown
cow; a named egg; a dispenser facing each way; peaceful difficulty; creative
picking of a mob with the middle button.

In the client (M5 run 2, 24 December): seen: cow, calf, zombie and bee stand where their eggs were
used.
