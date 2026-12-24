# VMC-097g — The locator bar

Status: Planned
Milestone: M6
Depends on: [VMC-052b](done/VMC-052b.md) (team colours).

Players see where the others of their dimension are on the bar over their hotbar. Vanilla
keeps a connection per receiver and transmitter (`ServerWaypointManager`); ValiMC sends
nothing yet, does not read the rule `locator_bar` and has no `/waypoint`.

- **What is sent:** a waypoint tracked, updated and dropped as `WaypointTransmitter`
  does: the block while the transmitter is in the receiver's view, its chunk outside it,
  the direction beyond 332 blocks; its team's colour or the one `/waypoint` gave.
- **Who is seen:** within the smaller of the transmitter's `waypoint_transmit_range` and
  the receiver's `waypoint_receive_range`. A sneaking player, one with a mob head or a
  carved pumpkin on, and a spectator are not seen; a spectator sees all.
- **Mobs** given a transmit range by an attribute transmit as players do.
- `/waypoint list` and `modify`; the rule turns it all off and on.

Each session works out its own bar from the published positions, at the pace vanilla
updates; no process holds all pairs. A server with one player does nothing.

Acceptance:

- Two and three players walking, sneaking, changing team, dimension and view distance get
  the packets vanilla's manager sends in the same order of positions (oracle stage).
- The bar comes back after a reconnect, a respawn and the rule turned off and on.
- 200 players cost under 1 ms a tick for each session's work, measured.
- Client: seen in the run with two clients (VMC-097f).

Reference: `ServerWaypointManager`, `WaypointTransmitter`, `Waypoint`,
`ClientboundTrackedWaypointPacket`, `LivingEntity.makeWaypointConnectionWith`,
`ServerPlayer.onAttributeUpdated`, `WaypointCommand`.
