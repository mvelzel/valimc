# VMC-046g — A boat in a minecart

Status: Done
Milestone: M7
Depends on: VMC-046a2, VMC-046b2. Slice 046g of [VMC-098](../VMC-098.md).

A minecart pushed a boat out of its way. In vanilla an empty one that moves takes the boat in, with
whoever sits in it, as it takes in a mob. This was the difference VMC-046b2 named.

- **Taken in:** an empty minecart that goes at least 0.1 a tick takes a boat, raft or
  chest boat within 0.2 of it. A boat is solid to a minecart, so one whose tick ends further
  off runs into it and stops, as in vanilla.
- **Under way:** the boat keeps the way it faces and its riders. It ticks as ever (wear, fire,
  sounds, mobs that climb in), but from rest, and it neither falls nor goes through a portal by
  itself. A player in it does not steer; the boat's riders take the minecart's falls.
- **Out again:** an activator rail, `/ride … dismount`, a teleport, a lead or the end of
  the minecart leave the boat where it is. No minecart takes it for 60 ticks.
- `/ride <boat> mount <minecart>`, `/summon` with a boat among the `Passengers` of a minecart,
  `/execute on vehicle`, and vanilla worlds both ways.

Acceptance:

- The minecart, the boat and all in it cross a border, a restart and a crash together, and leave
  the game and come back with a player in the boat.
- Observers see the boat in the minecart, also those who come later.
- A section without a boat in a minecart does no more than look at its vehicles once a tick.

Reference: 26.3 `OldMinecartBehavior.pushAndPickupEntities`, `AbstractMinecart`, `AbstractBoat`,
`Entity` (`startRiding`, `rideTick`, `removePassenger`, `canUsePortal`), `ServerEntity`,
`Leashable.setLeashedTo`.

## Decisions

- **Both sides name each other, and one place mends them** (`Section.CarriedBoats`). The
  minecart lists the boat among its passengers, the boat names its minecart. Once a
  tick what holds on one side only is let go of. So whatever takes one of them away (a
  hit, a command, an explosion) needs no code for the other.
- **The boat is a passenger of the third kind** beside players and mobs, not a mob: it stays with
  the owner of vehicles, and the mobs' sections in Rust only see that the seat is taken.
- **The minecart is saved with the boat's record** as a mob's vehicle is, and found again by it.

## Other than vanilla

- Vanilla lets `/ride` put any entity on any other. Here a boat gets on minecarts only, and
  other things that are not alive ride nothing.
- A minecart sent to another section by `/tp` leaves its boat behind, as it leaves its mobs.

Found on the way and put right: `/execute on controller` failed on a minecart or cushion
somebody sits on; a mob summoned on a boat or minecart sat on it only a tick later.

## Checks

Stage `command_scripts` has a boat put into, asked about, thrown out of and summoned in a
minecart, with where it sits (`ride.txt`). `test/minecart_test.exs` takes a boat with its
cow along the rails, through a crash, to an activator rail;
`test/player_riding_connection_test.exs` a player in a boat over a border, out of the game
and back; `test/anvil_entity_test.exs` goes to and from a vanilla world.

## Client scenarios

1. Lay twenty rails with an activator rail on a redstone block near their end. Put an oak boat on the
   rails, get a cow into it, and push a minecart towards it: the boat sits in the minecart with
   the cow in it and both glide along without jerks. At the activator rail the boat
   comes out, stays on the rails, and the minecart does not take it again.
2. Sit in the boat yourself and let another minecart come: the view goes along, the keys turn
   the paddles only, and sneaking gets out of the boat, which stays in the minecart.
3. A second player who comes near while the minecart runs sees the boat in it, not beside it.

Client runs of M7 (2026-12-26), all passed: a boat with a cow, and one with the player, ride in a
minecart and come out at the activator rail; a second player saw the same.
