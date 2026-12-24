# VMC-005f — Standing in a cauldron

Status: Done
Milestone: M5 ([VMC-096](../VMC-096.md))
Depends on: [VMC-005e](VMC-005e.md) (cauldrons in use), [VMC-031d](VMC-031d.md)
(dripstone over them, already live there), VMC-017b4 (fire and fluid contacts).

A cauldron did nothing to what stood in it. Now what it holds touches a body as vanilla's
does, in the same pass over the blocks a move met that fire, lava and water already use.

## What it does

- **Lava** in a cauldron ignites, clears freezing and hurts by 4, as lava does. Items and
  experience orbs burn up in it, except those fire cannot hurt.
- **Water and powder snow** in a cauldron put a burning player, mob, item or orb out, and
  the cauldron loses a level. One of powder snow turns to water as it does.
- **A powder snow block** breaks under a burning body it puts out: always for a player, by
  mob griefing for anything else. This was missing too and is the same rule.

Acceptance: contacts, order and levels equal vanilla's; a body that does not burn changes
nothing; a tick without a burning body in one costs nothing more.

## Decisions

- A contact with powder snow or a cauldron carries its cell. Whether the body still burns
  is judged when its turn in the order comes, by whoever applies the contacts, since a
  fire met in the same step may have lit it.
- The block's owner lowers it through the block rules, by the state it finds then, so two
  bodies in one tick take two levels, and comparators and game events follow as usual.

## Differences from vanilla

- A burning arrow or other projectile takes no level and melts no powder snow: projectiles
  have no block contacts yet.
- A player's own contact is applied by its connection, so its level goes a moment after
  the fire is out, and stays when the owner is busy with a write just then, as with
  trampled farmland. Boats and minecarts are too wide to get in.

## Checks

The `fire_contact` stage runs vanilla's callbacks for 34 orders of fire, fluids, cauldrons
and powder snow over 240 bodies each and compares fire, damage and the blocks after. The
`fire_geometry` stage covers reach: cauldrons of each level along every path, height and
pose. `cauldron_region_test` covers mobs, items and the game rule, and
`player_fire_connection_test` a connected player.

For the client: stand in a lava cauldron; burn and jump in one with water, then with powder
snow, and watch the level; run burning through powder snow; throw items into lava.

Reference: `LavaCauldronBlock`, `LayeredCauldronBlock`, `PowderSnowBlock.entityInside`,
`InsideBlockEffectApplier` of 26.3.

Client run 6, December 24, 2026: the water's level went down, powder snow became water and lava set the player alight.
