# VMC-097a — What a player sees and hears

Status: In progress
Milestone: M6
Depends on: [VMC-030](done/VMC-030.md).

Small differences on the screen and in the ears, from the "Differences" of older tickets
and the checklist.

**Being hit**
- The camera tilts from the side the hit came from (`hurt_animation`, `indicateDamage`).
- Same-item armour swaps play the equip sound.

**Sounds and particles**
- Sounds that vanilla ties to an entity follow it (`sound_entity`): shears, tridents,
  leads, a frog and a sniffer eating, a breeze deflecting.
- An arrow makes amethyst chime; a shelf mushroom sounds when something bounces on it.
- A passenger's landing sounds of the block; items, orbs, boats and projectiles raise
  bubbles in a bubble column.

**What is drawn**
- An entity appears with its data, equipment and riders in one frame (`bundle_delimiter`).
- Glowing and Silent hold for any entity; arrows and stingers stuck in other players show.
- The wither's bar has its hover text; displays show when their chunk loads late.
- A landed falling block does not flicker (`add_transient_block`); a fireball turned aside
  flies on without a jump (`projectile_power`); a teleport is sent as one.

**Game events** nobody raises yet, which sculk hears: `/setblock … destroy`, spawners,
evokers, a campfire's finished food, shears on tripwire and vines.

Acceptance:

- The packets each case sends equal vanilla's (a stage's cases or a connection test).
- Nothing is added to a tick that has none of these.

Client: a hit from the left, right and behind; a sheep shorn while it walks; an arrow at
amethyst; a boat over a bubble column; falling sand landing.
