# VMC-046a — Players riding, and boats

Status: Done
Milestone: M5
Depends on: [VMC-044e4](VMC-044e4.md) (mobs riding mobs).

A player can ride: board an entity, steer it, be carried by it, get off, and
find it again after a disconnect. Boats, rafts and their chest forms are the
first vehicles. Minecarts (046b), horses (046c), the other mounts (046d) and
jockeys (046f) build on the relation, the movement check and the rules below,
and add only their own vehicle.

Slices, each landed on its own:

- [VMC-046a1](VMC-046a1.md): boats and rafts as entities, without riders.
- [VMC-046a2](VMC-046a2.md): riding, for players and mobs.
- [VMC-046a3](VMC-046a3.md): chest boats.
- [VMC-046a4](VMC-046a4.md): leaving with a vehicle: disconnects and portals.

## Design

**One relation, held by the vehicle's section.** The vehicle's body in the
store lists its passengers in order: a uuid, a network id and whether it is a
player or a mob. VMC-044e4 keeps who rides whom among mobs in the native
`MobSection`; a vehicle that isn't a mob (a boat, later a minecart) stands there
as a **mount**, given anew before each mob tick with its type, position, yaw and
passengers. Mobs then board, sit, turn and tick by one set of functions,
whatever carries them, and the store takes the resulting list back. A mob that
players ride (a horse) lists them in its native row the same way.

**The saved fact is the rider's.** A mob's record names its vehicle's uuid. A
player's record holds its vehicle only when the player leaves with it (stowing,
below). A vehicle's record never names its riders, so no pair of records can
disagree.

**Who moves a vehicle.** A vehicle whose controlling passenger is a player is
moved by that player's client: `move_vehicle` goes to the vehicle's section,
which checks it as vanilla's `handleMoveVehicle` does (speed, the vehicle's own
collision from the last good position, new collisions) and either takes it or
answers with the server's position. Any other vehicle is moved by its section's
tick. The check takes a box, a step height and a velocity, so it serves every
later vehicle.

**The rider's session.** `player.vehicle` is nil or the vehicle's id, uuid and
section. A player who isn't riding pays one nil match. A rider's
session asks the vehicle's section for everything (mount, get off, paddles,
movement) and learns its seat from it once a tick, as an effect on the player,
through the same path as other owner-to-player effects.

**A vehicle and its passengers are always in one group.** The player's home
section is its vehicle's, not the one under its own feet, for as long as it
rides. Merges, splits and transfers between groups then carry both, in the
receipts they already have: a group hands over sections with the players at
home in them. A player whose jobs are still running follows as soon as they end;
until then its messages are passed on to the section's new group.
A driven vehicle may not enter a section of another group; its move is refused
until the regionizer has joined the groups, which it does within three
sections. A vehicle that crosses into another section of its group moves as
one cohort with its passengers, as mob stacks do.

**Stowing.** When a player leaves a group without its section (a disconnect, a
portal, a change of dimension), the vehicle can go with it: the group removes
the whole stack from its section and puts it in the player's record, in one
commit record. The reverse, on arrival, is one commit too. A crash therefore
finds the vehicle in exactly one of the two places. This is vanilla's
`RootVehicle`. A disconnecting player takes only a vehicle without a second
player; else it gets off and the vehicle stays, as in vanilla. Through a portal
the first player takes it and the second follows on its own.

**What ends a ride.** Sneaking, a second vehicle, death, sleep, spectator mode,
a teleport by command, a changed dimension without the vehicle, the vehicle's
removal, and being ejected by it. All go through one function of the section
that picks the dismount place and tells the session.

**Replication.** A vehicle's tracker sends `set_passengers` when its list
changes and when an observer starts tracking it or one of its passengers. A
passenger's tracker sends rotation and entity data only, and a full position
once it gets off. The rider's own client is sent `set_passengers` directly,
before its next move.

Acceptance, over all slices:

- Boats, their riders and their chests behave as vanilla's in the oracle.
- No order of merges, splits, handoffs, disconnects, portals, crashes and
  restarts loses or duplicates a vehicle, a rider or a chest's items.
- A player who isn't riding costs nothing extra per tick.

Reference: 26.3 `Entity` (riding), `VehicleEntity`, `DismountHelper`,
`vehicle.boat.*`, `ServerGamePacketListenerImpl` (`handleMoveVehicle`,
`handlePaddleBoat`, `handlePlayerInput`), `ServerPlayer`, `PlayerList`,
`ServerEntity`, `BoatItem`, `BoatDispenseItemBehavior`.

Checks: each slice's. Client: one run played all slices alone: boarding and leaving
on water, land and ice, collisions, bubble columns, chest boats, a hopper below one,
a cow aboard, leaving and coming back, and the way through a portal and back all
look right. What needs a second player is left to the connection tests.
