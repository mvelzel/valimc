# VMC-046e — Gliding and firework rockets

Status: Awaiting client
Milestone: M5
Depends on: [VMC-046a](VMC-046a.md) (a rider does not glide),
[VMC-044e6](done/VMC-044e6.md) (rockets as bodies).

An elytra could be worn but not flown, and a firework rocket did nothing in a player's
hand.

## What it does

- **Gliding** starts when the client asks in the air with an elytra on (any item that
  glides, in the slot it is made for), and ends on the ground, at a ladder, in creative
  flight, in a vehicle, by Levitation or with an elytra about to break. The player
  leaves and comes back gliding.
- **Flight** follows vanilla's: the look turns and lifts, a dive gives speed, a shallow
  glide counts as a fall of a block at most. A wall that takes the speed hurts. Every
  second wears the elytra a point.
- **The movement check** allows a glider three times the distance, and
  `elytra_movement_check` turns it off for gliders alone.
- **Rockets** push a glider until they burn out, go up from a block they are used on,
  fly from a dispenser, and load into a crossbow from a hand. A rocket's bursts hurt who
  it pushes.
- Others see the glide, with the glider's velocity; the distance counts as
  `aviate_one_cm`.

## Decisions

- The player kernel flies the glide in the server's own tick, as every other motion. It
  tells the session whether the glide goes on and what a wall did
  (`Valimc.Player.Gliding`).
- A rocket on a glider is a body of its section that is held at the player each tick,
  while the session counts the rocket's ticks itself and hands the push to the kernel.
  The two agree on the lifetime when it is launched. A rocket that hits something first
  tells the session.
- The glide is the shared flag of the player's input, as sneaking and sprinting are, so
  everything that asked for it already (the mace, the spear) reads the real one.

## Checks

The `glide` stage compares 720 glides (looks, speeds, Slow Falling), 66 walls and which
stacks glide in which slot with vanilla, bit for bit. The `projectiles` stage flies 15
rockets that push a glider to their end. Both found nothing wrong in the new code; the
latter found the distance of an explosion rounded once where vanilla rounds at every
step.

Over a connection: starting on the ground and in the air, 45 ticks of flight with their
wear and distance, landing, coming back in flight, a rocket's push and its burst, a wall,
and a rocket used on a block.

For the client: glide off a height and land; dive and pull up; fly into a wall; rockets
in flight, from the ground, from a dispenser and a crossbow; see another player glide;
leave and come back in flight.

## Left

- The game event of a glide, for sculk, is VMC-051e's.
- A rocket used in flight does not yet let go of the animals the player leads
  ([VMC-043j3](VMC-043j3.md)).
- Fireworks are not crafted yet: special crafting recipes are in the
  [backlog](../backlog.md).
