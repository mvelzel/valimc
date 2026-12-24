# VMC-097a — What a player sees and hears

Status: Done
Milestone: M6
Depends on: [VMC-030](VMC-030.md).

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
amethyst; a boat over a bubble column; falling sand landing; a text display in a far chunk as one flies there;
arrows stuck in another player.

## Result

- The camera tilts from the side of the hit, and armour swapped for its like is heard.
- A sound tied to an entity follows it. Frogs, sniffers, shears, leads and a breeze's
  deflection use it.
- Things appear in one frame with their data, equipment and riders, glow and keep silent
  whatever they are, and carry the arrows and stingers stuck in them.
- What bounces on a shelf mushroom sounds. The bounce takes the block 0.2 under the body,
  as vanilla; it used the one it stands in.
- Crystals and other types that never move are teleported as one, fireballs send their
  power with their motion, and a landed block shows at once to who saw it fall.
- Spawners, evokers, a campfire's finished food and shears are heard by sculk. Shears no
  longer set off a tripwire's trap.
- Displays already waited for their chunk, and `/setblock … destroy` and shears on vines
  were already heard.

Differences kept: the wither's bar has no hover text, which the game never shows. `/tp` of
an item, a projectile or a TNT reaches watchers as a position. A thrown trident and a
hatched ghastling are heard where they started.

## Seen in the client

Hits tilt the view to the side they came from; wool jumps off a shorn sheep; an arrow chimes on
amethyst, breaks a chorus flower and a decorated pot; a boat on a column shakes and is thrown up;
arrows stay in another player's body. Not looked at: a landing falling block and a display in a
far chunk, both held by tests.
