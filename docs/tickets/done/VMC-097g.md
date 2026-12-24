# VMC-097g — The locator bar

Status: Done
Milestone: M6
Depends on: [VMC-052b](VMC-052b.md) (team colours).

Players see where the others of their dimension are on the bar over their hotbar. Vanilla
keeps a connection per receiver and transmitter (`ServerWaypointManager`).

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

## How it works

- Whoever owns an entity writes its row of one table, `World.Waypoints`: a player's session
  once a tick (`Player.Waypoint`), a mob's section (`Section.Waypoints`) for the mobs whose
  own transmit range was changed. While nobody else plays, a player's steps are not written.
- Each connection reads its dimension's rows once a tick and works its packets out from them
  and its own place and view (`Session.LocatorBar`).
- A row says when vanilla would drop the waypoint and track another (a respawn, `/waypoint`)
  and when it would only track it again (a range or team changed).
- A player's icon is in its file and in a vanilla world's `locator_bar_icon`; a mob's was
  kept already and is read now. `/attribute` changes both ranges of a player.

## Unlike vanilla, on purpose

- One look a tick: steps within a tick are one, and a waypoint tracked again just as its
  client has it is not sent again when only the player moved.
- A new view distance or game mode shows at once, not with the next move.
- A team's change does not reach the managers of other dimensions, where vanilla creates
  waypoints of players who are not there; nor does it show a hiding player to a spectator.
- `/waypoint modify` works in the entity's own dimension and does not make one who transmits
  nothing a waypoint. The list is in the order of UUIDs, not of a hash set.
- A mob that would transmit only by an item it wears, without a range of its own, does not.

## Results

- The stage `waypoints` runs vanilla's manager and connections: 400 rounds of two or three
  players, half with a mob, 24,734 steps, 10,842 packets, all the same for each waypoint.
- `test/locator_bar_connection_test.exs`: a death, a new connection, the rule off and on,
  sneaking, distance, `/waypoint`, and a mob over a section's border until it dies.
- 200 walking players (`bench/locator_bar.exs`): each one's work a tick is 0.11 ms (median)
  and 0.22 ms (99th percentile) within 200 blocks, 0.19 and 0.31 ms over 4,000 blocks. The
  most of 40,000 was 6 ms, on a machine busy with other work.

## Seen in the client

With two clients: the mark points at the other, shrinks with distance, goes when the other sneaks,
wears a pumpkin or is in another dimension, and comes back.
