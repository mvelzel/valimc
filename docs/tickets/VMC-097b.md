# VMC-097b — Hands, projectiles, boats and rails

Status: In progress
Milestone: M6
Depends on: [VMC-030](done/VMC-030.md).

**Hands**
- A compass used on a lodestone points to it, a stack gives one away, and the compass
  forgets a lodestone that is gone (`LodestoneTracker`), with its advancement.
- Shears on the tip of kelp, weeping, twisting and cave vines stop its growth.
- A mob head clicked on a note block's top is placed.
- A block placed into a mob, boat or minecart is refused by the server.

**Projectiles**
- One breaks a chorus flower, a decorated pot and, as a trident, dripstone; the rule
  `projectiles_can_break_blocks` and `mobGriefing`'s part in it.
- `ender_pearls_vanish_on_death`: pearls in the air go or stay when their thrower dies.
- A TNT minecart and an arrow at an item frame blame who sent them.

**Boats, minecarts and rails**
- A boat takes a lead and is pushed by an empty minecart; minecarts push armour stands.
- A detector rail reacts at once over a section's border; a comparator reads an unopened
  loot minecart by opening it, as vanilla does.

Acceptance:

- Each compared with vanilla's classes in a stage, or, for hands, over a connection.
- A lodestone compass survives a restart and goes to and from vanilla worlds.

Client: a lodestone compass set, the lodestone broken; a vine shorn; an arrow at a
decorated pot and a chorus flower; a boat led by a lead.
