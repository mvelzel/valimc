# VMC-045b2b — Building the wither, and wither roses

Status: Done
Milestone: M5 bosses ([VMC-096](../VMC-096.md))
Depends on: [VMC-045b2a](VMC-045b2a.md).

Soul sand and skulls stay blocks. They become a wither.

## Scope

- Three wither skeleton skulls on a T of soul sand or soul soil, the last one placed by a
  hand or a dispenser, become a charging wither: not on peaceful, in any direction.
- A dispenser puts a skull only where it completes a wither, else on whoever stands there.
- `summoned_entity` for the players within 50 blocks.
- What a wither kills leaves a wither rose, as a block or as an item.
- A wither rose withers who touches it, and an open eyeblossom poisons a bee.

Acceptance: every pattern vanilla takes and none it does not; the pattern may lie across
sections; a rose or eyeblossom nobody touches costs nothing.

Reference: `WitherSkullBlock`, `DispenseItemBehavior`, `LivingEntity.createWitherRose`,
`WitherRoseBlock`, `EyeblossomBlock` of 26.3.

## Decisions

- A wither is one more pattern of the golems' search in the block rules, looked for only
  when somebody places a skull: a skull a command or a piston brings builds nothing, as in
  vanilla.
- A mob's death names the wither behind it, and the section it died in plants the rose. A
  player's own death asks the owner of the ground for one.
- The blast of the skull that killed breaks the soil below the rose, which then lies as an
  item, as in vanilla. What a projectile killed now drops before its blast, a ghast's
  fireball included.
- What an eyeblossom does is a fact of its state, like a wither rose's, and only a bee
  heeds it.

## Differences from vanilla

- A mob leaves a rose only while the wither that killed it is in the same group of
  sections, the loaded ground around the fight.

## Checks

`redstone` builds withers in vanilla and here: every fourth scene sets some 24 of them in any
of the 24 turns, with either sort of skull, the last placed by somebody or by nobody, with a
missing block, one in the way or the wrong skull. All 339 that vanilla makes come here, at
the same place and facing the same way, with the same broken blocks and events.

In a region: a dispenser sets a skull only where a wither may come of it and never on
peaceful; the last one builds a wither across the border, with a third of its health; a
rose grows in soil where mobs may grief, else it drops; an open eyeblossom poisons a bee and
no pig. Over a connection: a player who sets the last skull gets the advancement, and one a
wither kills leaves a rose.

For the client: build a wither standing and lying, the last skull first in the middle, then
at a side, and by a dispenser; see it charge and explode. Set the skulls first and the sand
last: nothing comes. Let it kill a cow on grass and take the rose; walk through a rose.

Client run 6, December 24, 2026: built lying down it came to life, with the sand last it stayed blocks. A cow it killed left a rose, which withered the player.
