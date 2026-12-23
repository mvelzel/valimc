# VMC-057a — Malformed and abusive clients

Status: Done
Milestone: M5
Depends on: [VMC-055a](../VMC-055a.md); follows [VMC-077a](VMC-077a.md).

One client's packets run at the group that also hosts the players around it. This
slice makes sure that what a client sends costs itself: no failure that reaches
another player and no work without a bound.

## What changed

- **A failed call ends one session.** `Player.Host` caught exceptions in a session's
  callback but not exits, so a call another process did not answer stopped the group
  and everyone in it.
- **An input window.** A connection has at most 64 play packets waiting at its group.
  A mark follows every 32nd; the session returns it once it has handled them, and
  until then the socket is not read. A session whose packets took more than 10 ms of
  the group's tick keeps the mark for its next ticks (it owes 100 ms at most).
- **Limits delay instead of disconnect.** Past 400 packets or 4 MiB in a second the
  connection stops reading until the next second. An honest client's packets arrive
  all at once after a network stall and used to end its session. The keepalive does
  not time out while the group is what the client waits for.
- **Creative items** are decoded in the connection, and a player without infinite
  materials has them ignored unread. Before, any survival player could make its group
  decode 400 large items a second.
- **View distance** changes once a second at most; the last request wins.
- **Slow readers.** A connection whose write had to wait checks its own mailbox, and
  ends above 1,024 messages.
- **Before play.** One public address may have 32 connections open that do not play yet
  (`VALIMC_MAX_LOGINS_PER_ADDRESS`); private and local addresses, which are proxies
  and port forwarders, are not limited. A status is answered once per connection, as
  vanilla does. A wrong RCON password is answered after 0.4 s.
- **Logs.** Warnings a client can cause are written 20 times a minute at most.
- **Strings** are limited in UTF-16 characters, as vanilla's, and counted only when
  their bytes could exceed the limit.
- **Attacking a player** raised an error that disconnected the attacker. It does
  nothing now, and attacking oneself disconnects as in vanilla; the fight itself is
  [VMC-096](../VMC-096.md)'s slice 037r.

Vanilla has no packet limit by default and no limit per address; both are ValiMC's.

## Results

Cost of one packet at the group (flat world, Apple M4, other work running): 5 to
60 µs for most, 110 to 170 µs for using an item on a block, 200 to 370 µs for the
longest move. A creative item with 1,000 data entries sent by a survival player went
from 2.3 ms to 0.1 ms.

Five clients sending as fast as their sockets take it, and how long a message to their
group waits (quiet: 0.2 ms at the 99th percentile):

| Packet | p99 | Longest |
|---|---:|---:|
| Use an item on a block | 17 ms | 34 ms |
| Moves of 9 blocks | 40 ms | 44 ms |
| Creative items with 1,000 data entries | 32 ms | 36 ms |
| Game rule requests | 41 ms | 55 ms |

All five stay connected at the packet limit, and so does the player beside them.

400 random payloads for each of the 69 play packets, run in a live session: no exit, no
packet over 20 ms, and every exception ends only the sender. That run found the attack
error above.

Tests: `test/abusive_client_test.exs`, with `test/malformed_packet_connection_test.exs`.

## Known limits

A creative player can store items with up to 2 MiB of data, as in vanilla, and everyone
near them pays for it: creative is for people who are trusted. An exception between two
effects of one packet keeps the first.
