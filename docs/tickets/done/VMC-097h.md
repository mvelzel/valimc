# VMC-097h — What is thrown meets blocks and portals

Status: Done
Milestone: M6
Depends on: [VMC-030](VMC-030.md).

A projectile flies through blocks as if they were air: a bubble column does not push
it, fire and lava do not light it, a water cauldron and powder snow do not put it out,
and it uses no portal. An ender pearl thrown into an End gateway does nothing, though
vanilla players cross the outer islands that way. A pearl also leaves vanilla's path in
other places: it keeps no chunks loaded, does not go and come back with its player, and
stays when they die.

**Blocks along the path** (`Entity.applyEffectsFromBlocks`)
- Thrown things, fireballs, arrows, fireworks and fishing hooks meet the blocks on their
  way: bubble columns, honey, cobweb, fire, lava, powder snow and cauldrons.

**Portals** (`Projectile`, `Entity.handlePortal`)
- Everything thrown but the fishing hook uses nether portals, End portals and End
  gateways in the tick it reaches them, and then waits two ticks. One that reaches a
  portal does not hit what is behind it.
- A pearl loses its speed in a gateway. It leaves the End for the Overworld only when its
  player has seen the credits.

**Ender pearls** (`ThrownEnderpearl`)
- One keeps its own chunk ticking for 40 ticks at a time while its player is online.
- It leaves with its player and is back when they are (`ender_pearls` of the player's
  file), in the dimension it was in.
- One that lands in another dimension takes its player there.
- Under `ender_pearls_vanish_on_death` it is gone when its player dies.

Acceptance:

- The stage `projectiles` compares flights through each of these blocks with vanilla.
- Over connections: a pearl through a gateway and through a nether portal, a pearl that
  flies on past the loaded chunks, one that outlives a logout, one whose player dies.
- A section holding travelling projectiles merges, splits and is saved like before; one
  whose journey fails flies on.
- Pearls go to and from vanilla player files.
- What the walk through the blocks costs a flight through air is measured.

Reference: 26.3 `Projectile`, `ThrowableProjectile`, `AbstractArrow`,
`AbstractHurtingProjectile`, `ThrownEnderpearl`, `ServerPlayer.registerEnderPearl`,
`Entity.applyEffectsFromBlocks`, `EndGatewayBlockEntity`, `TicketType.ENDER_PEARL`.

Client: a pearl thrown into an End gateway; an arrow shot through fire that lights a
target; a pearl in a bubble column.

## Result

- The flight kernel walks each step through the blocks it passes and returns what it
  met: fire, lava, water and powder snow, honey, cobweb, bubble columns (with their
  particles) and portals. `Projectiles.passed/3` applies it.
- A thrown thing that reaches a portal stops there and travels like items and mobs do.
  One whose journey fails flies on.
- Pearls are part of their player's durable state. The section reports one every five
  ticks, so after a crash a pearl is at most that far behind.
- Every projectile except shulker bullets and llama spit, and primed TNT and falling
  blocks, now cross to and from vanilla worlds.
- While testing, everything but a player turned out to freeze at the far side of a
  portal when nobody was near. Each arrival now holds vanilla's portal ticket.
- A flight step through air costs 0.77 to 0.89 µs in the kernel, from 0.61 to 0.65
  before (`bench/projectiles.exs`): the walk reads the blocks passed. A thousand arrows
  in the air cost 0.3 ms a tick more.

Differences kept: the side reported for a hit inside a cauldron, hopper, composter or
scaffolding is that of the outline, where vanilla uses the interaction shape. It decides
only where a potion's or an egg's effects are centred, by less than a block.
Lingering clouds are not exported.

In the client (M6 run 2, 24 December): a pearl through a gateway to its exit, an arrow through fire that lit a cow. PASS. A pearl whose exit lies over the void falls into it, as in vanilla.
