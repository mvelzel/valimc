# VMC-057b — Many clients

Status: In progress
Milestone: M7
Depends on: [VMC-056f](VMC-056f.md). Slice 057b of [VMC-098](VMC-098.md).

How many players the server carries, by the shape of what they do, what breaks first, and that
repaired. The shapes are those of `bench/swarm.py`: everyone joining at once, together, building,
apart, exploring, slow readers, clients that break off.

Done when, for each shape:

1. The number of players inside 50 ms at the 99th percentile is measured, on the development Mac and
   with the server limited to two cores.
2. Past it the server slows down without disconnecting anyone who answers, and nothing anyone did is
   lost: positions, inventories and blocks survive a stop.
3. What gave way first is named, and repaired where the repair is worth it.

## What gave way, and what was done

Measured on the development Mac (Apple M4, 10 cores) with `bench/swarm.py`, a flat world and 30
seconds after everyone has their view.

1. **The tick waited behind its players' packets.** At 100 builders in one place a group did 0.6 ticks a
   second and answered after 1.5 s. A due tick now goes before the messages that wait, players tick
   with their group instead of on timers of their own, the packets of one read come as one message,
   and a client's input window (VMC-057a) is what slows a crowd down.
2. **Erlang lost messages, or stopped.** With 200 players the server hung or the whole VM crashed. The
   cause is in OTP itself (`recv_marker_reuse` in `erl_proc_sig_queue.c`, up to 29.2.1 and in its
   development branch of December 2026). A process that waits for a reference it made gets a marker in
   its mailbox. When it holds one such marker while it makes eight others, with signals not yet
   looked at, the wrong marker is taken out. Fifty lines of Erlang repeat it in seconds: five of five
   runs crashed 29.2.1, none with the one line put right, none when compiled with `no_recv_opt`.
   Every module of ValiMC with a `receive` of its own is compiled so, which the audit checks.
3. **Each step, swing and changed block was sent to each player by itself.** That was a fifth of the
   group's time at 200 players, and as many wakeups and socket writes for the connections, which used
   five times what the group did. The group's outbox (`World.Outbox`) notes an event once and sends
   each connection everything in one message, which becomes one write.
4. **Each connection copied every view near it at each tick**, 40,000 for 200 players. It now reads a
   few numbers an entity from one shared binary a chunk (`Session.EntitySight`).
5. **Work per player and tick that only a change needs**: the values status effects give, a player's
   packed data for who starts seeing it, players' positions packed for each run of the block rules.
   Natural spawning counted the chunks around each of 200 players and not around the 25 chunks they
   stood in. A placed block asked the player list for every player in view.
