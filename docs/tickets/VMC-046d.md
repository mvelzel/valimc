# VMC-046d — The other mounts

Status: In progress
Milestone: M5
Depends on: [VMC-046c](done/VMC-046c.md) (players on mobs), [VMC-043d](done/VMC-043d.md)
(striders, ghasts), [VMC-031d](done/VMC-031d.md) (dried ghasts).

Everything else a player rides: saddled pigs and striders, camels, happy ghasts and
nautiluses. The last three do not live yet, so their slices bring the whole mob.

Slices, each landed on its own:

- [VMC-046d1](done/VMC-046d1.md): pigs and striders under a saddle, steered and boosted.
- [VMC-046d2](done/VMC-046d2.md): camels and camel husks.
- [VMC-046d3](done/VMC-046d3.md): nautiluses and zombie nautiluses.
- [VMC-046d4](VMC-046d4.md): happy ghasts, ghastlings and the dried ghast's end.

## What vanilla has

| Mount | Steered by | Seats | Gear | Its own |
|---|---|---|---|---|
| Pig | The first rider holding a carrot on a stick | 1 | Saddle | Boost, lightning |
| Strider | The same with a warped fungus on a stick | 1 | Saddle | Boost, walks on lava, looks for solid ground for who gets off |
| Camel | Its saddle | 2 | Saddle | Dash, sits and stands, always tame |
| Camel husk | Its saddle, or the husk on it | 2 | Saddle | A monster's despawning, no young |
| Happy ghast | Its harness | 4 | Harness | Flies, stays still under those who stand on it, home, leads, heals in clouds |
| Nautilus | Its saddle | 1 | Saddle, armour | Tamed by food, swims, dashes, breath for its rider, fights |
| Zombie nautilus | The same | 1 | The same | Burns in the sun, two variants |

## Design

- **Who steers** is asked of the kind with what its first rider holds
  (`Kind::drivable`), so the session, the section and the tick agree on it.
- **How many it carries** and **where each sits** are the kind's too; the seats of
  the sections and of the sessions read the same function.
- Camels are a breed of the horses' family for their gear, seats and jumps, with a
  brain in place of the horses' goals. Nautiluses share the horses' menu and their
  gear rules, not their family.
- A driven mob moves by its client's word whatever it travels in: land, water, lava
  or air (`physics::vehicle::drive`).

Acceptance, over all slices:

- Behaviour matches the oracle stages named in each slice.
- No order of merges, handoffs, disconnects, portals, crashes and restarts loses or
  duplicates a mount, its riders or its gear.
- A section without these mobs ticks as fast as before.

Reference: 26.3 `Pig`, `Strider`, `ItemBasedSteering`, `FoodOnAStickItem`,
`animal.camel.*`, `animal.happyghast.*`, `animal.nautilus.*`, `DriedGhastBlock`,
`AbstractMountInventoryMenu`.

Checks: each slice's. Client: one handoff for all slices.
