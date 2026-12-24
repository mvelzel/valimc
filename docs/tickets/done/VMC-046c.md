# VMC-046c — Horses and llamas

Status: Done
Milestone: M5
Depends on: [VMC-046a](VMC-046a.md) (riding), [VMC-043g](../VMC-043g.md) (tamed
animals), [VMC-039d](../VMC-039d.md) (lightning).

Horses, donkeys, mules, skeleton and zombie horses, llamas and trader llamas are
vanilla's `AbstractHorse` family: tamed by riding, fed, saddled, armoured, given a
chest, ridden with a charged jump, bred, led in caravans.

Slices, each landed on its own:

- [VMC-046c1](VMC-046c1.md): the family without riders: data, attributes, goals,
  food, breeding, caravans, llama spit, spawning, sounds, saving, import and
  export.
- [VMC-046c2](VMC-046c2.md): players on mobs: mounting, taming, steering, the
  charged jump, falls, getting off, leaving with the horse.
- [VMC-046c3](VMC-046c3.md): saddle, armour, carpets and chests, with their menu.
- [VMC-046c4](VMC-046c4.md): the skeleton trap, zombie horsemen, and the
  trader's llamas.

## Design

**One family in Rust.** `animals/equine/` holds what `AbstractHorse` is; each
species adds its own parts, as `Species` does for every other animal. Its flags,
temper, owner, strength, variant, chest and trap are its data. Its counters
(grazing, standing, mouth) are its mind's, as vanilla does not save them.

**A mob that players ride keeps them in its native row.** The passenger list of a
mob vehicle (VMC-044e4) names players too; the section stays the only record of
who rides. `Section.Riding` answers the same requests for a mob as for a boat, so
the session (`Player.Riding`) does not know which kind it sits on.

**A saddled one is its rider's.** With a player as controlling passenger the mob
does not think or travel: its place comes from `move_vehicle`, checked by the
same `physics::vehicle::drive` with a horse's step height, and its fall and its
steps from that move. Without a saddle it runs by itself, with the player on it.

**The horse's chest is its body's**, as a chest boat's is: the items are data of
the mob, changed through its section, and the menu is a view on them. No second
store and no transfer between two records.

Acceptance, over all slices:

- Behaviour matches the oracle stages named in each slice.
- No order of merges, splits, handoffs, disconnects, portals, crashes and
  restarts loses or duplicates a horse, its rider, its gear or its chest.
- A section without the family ticks as fast as before (mob benchmark).

Reference: 26.3 `world.entity.animal.equine.*`, `RunAroundLikeCrazyGoal`,
`LlamaFollowCaravanGoal`, `RandomStandGoal`, `SkeletonTrapGoal`, `LlamaSpit`,
`HorseInventoryMenu`, `AbstractMountInventoryMenu`,
`ServerGamePacketListenerImpl` (`handleMoveVehicle`, `handlePlayerCommand`),
`WanderingTraderSpawner`.

Results: the mob benchmark's scenes without the family, 200 mobs, medians of five
alternating runs against main before the four slices: `mixed` 1,155 against 1,156 µs
a tick, `night` 879 against 860, inside its runs' spread (844 to 900). `herd` holds
horses, which stood still before, and takes 8% longer now that they live.

Checks: each slice's. Client: one run bred, tamed, geared and rode them, through a
portal and a restart, and fought a skeleton trap. It found that a dispenser put no
chest on a donkey, mule or llama; it does now.
