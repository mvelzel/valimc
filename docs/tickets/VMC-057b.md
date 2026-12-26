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
6. **A block changed near someone was told to their connection**, which asked to be moved again. 300
   builders made 6,000 of those messages a second, each a call back into the group. What changed beside
   a player is now noted in the group for the tick that moves them (`World.Changes`).
7. **A section read its whole group where it needed what stands around it**: the entities a shot, a
   mob, a cart, a boat or a leash may meet. That grows with the square of the sections in the group,
   and twenty players 400 blocks apart make one group of 141 sections. They now read the sections near
   them.
8. **Every garbage collection of a large group was a full one**, because its binaries alone filled the
   space Erlang gives them by default. A group with players starts with room for them.
9. **A client that read nothing for two seconds was thrown out**, twenty of twenty slow readers. It now
   has fifteen seconds; what waits for it is bounded by its input window and the keep-alive.
10. **More than 128 connections in one instant are refused by macOS** (`kern.ipc.somaxconn`), before
    any server sees them. The bench joins 200 a second.
11. **Every checkpoint of a section copied its whole group.** The function that gave the checkpoint's
    report its address held the section's state, and with it every section beside it: 25 MB copied
    five times a second, where the checkpoint itself needs 0.2. With twenty players 400 blocks apart
    the group went from 11 to 16 ticks a second, an answer from 86 to 47 ms and the last view from 85
    to 32 s. A checkpoint is given the epoch now, not a function.
12. **Block rules that did nothing cost as much as the rules.** Each section unpacked 25 empty lists
    and looked up the same game rules, weather and border, 175 times a tick. A run without an outcome
    returns at once and a tick reads the level once: 12.5 ms a tick became 6.9 in that group.
13. **The bench took a pause for a whole view.** A client called its view complete after 1.5 s
    without a chunk, so a server that generates slowly looked quick. It counts its chunks now, and
    the entities it was shown, which tells whether two servers did the same.
14. **A chunk that changes all the time did not reach who joined there.** What its group answered was
    dropped at the next change and asked for again, and the nearest chunks, which wait, held up the
    rest: of 300 builders 68 never had their whole view. The chunk now goes out before its change.
15. **A command did nothing to a player whose group was a second behind**, and said that it failed.
    `/tp` was lost on half of 400 players who joined at once. It now waits ten seconds.
16. **All mobs of a group took their turns one after another.** Players 400 blocks apart are one group
    for ValiMC, and one process ticks a group: twenty of them, with 2,240 mobs around, took 52 ms a
    tick, 19 of them mob turns. Sections at least three apart touch none of the same mobs, so their
    turns now run side by side (`World.MobTurns`): 10 ms, a tick of 46, an answer in 53 ms where it was
    70, for a third of a core more. A test holds that they do the same either way. It needed Erlang
    told to wake a sleeping core at once (`+swt very_low`); by default two pieces of work of 0.3 ms ran
    one after another on an idle machine. The other shapes are as fast as before with it.

Two findings about measuring:

- **Another program can take the fast cores.** One run of 200 builders answered after 2 s and looked like
  a regression; the same release answered in 9 ms an hour later. The bench now counts what others use
  of the machine during a run and repeats one that was disturbed.
- **A stall is made up for.** With the server frozen for two seconds under 200 builders (`--pause`), the
  median answer over the run stays at 16 ms and nobody is lost.
