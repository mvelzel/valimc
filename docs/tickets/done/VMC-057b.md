# VMC-057b — Many clients

Status: Done
Milestone: M7
Depends on: [VMC-056f](VMC-056f.md). Slice 057b of [VMC-098](../VMC-098.md).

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

## How many players

Players inside 50 ms at the 99th percentile, from a block action to its answer, with the release of
03ef9cfe5. Counts were tried in steps, so the limit lies between the two numbers.

| Shape | All ten cores | Two cores | What gives way first |
|---|---|---|---|
| Joining at once, standing | 400 (31 ms), no more tried | 200 (12 ms), no more tried | – |
| Walking together | 200 (30 ms); 250 at 53 ms, 300 at 1.8 s | 100 (15 ms); 200 at 2.4 s | the one process of the group, which reads every player's packets |
| Building side by side | 250 (39 ms); 300 at 1.2 s | 100 (17 ms); 200 at 55 ms | the same |
| 400 blocks apart, with 150 mobs each | 10 (8 ms); 15 at 115 ms | 10 (10 ms); 15 at 111 ms | the tick of the one group they all make |
| 2,000 blocks apart, with 150 mobs each | 40 (6 ms); 50 at 147 ms | 10 (5 ms), no more tried | the machine: 9.5 of its 10 cores |
| Flying into new terrain, 400 apart | 10 (39 ms); 15 at 106 ms | 10 (49 ms); 15 at 102 ms | the tick of their group |

- 200 players walking together and 200 builders are one group in one process, so more cores do not
  help the group itself; they carry the 200 connections.
- **Past the limit nobody is lost.** At 300 players, walking or building, all 300 stayed, the tick
  kept 20 a second and answers took one to two seconds. After a stop, and after the server was
  killed, all came back with what they held, their blocks as they were and, but for 1.5 blocks
  after the kill, where they had stood.
- **Slow readers.** Of 200 players 20 read 20 kB a second, a tenth of what they are sent. The other 180
  kept answers in 27 ms; the 20 were let go, as what waits for a client is bounded and they never
  caught up.
- **Clients that break off** after 5 to 8 seconds and join again, 200 at a time: answers in 94 ms at the
  99th percentile, 39 in the median.
- **What stays the weakest** is players a few hundred blocks apart: their loaded sections touch, so
  they are one group. Twenty explorers so make 7,700 simulated chunks and a tick of 57 ms, 15 to 17
  a second. Its time is spread: 18 ms entities, 17 block rules, 8 spawning, 7 mobs side by side. To
  cut a group where nobody interacts would be a change of ownership, and is not part of M7.

Three findings about measuring:

- **A place in the sea is no place.** `/spreadplayers` refuses it, as vanilla does, and the player stays
  at the spawn. Seven of twenty did so in one shape. The bench now looks further around and counts who
  was never placed.

- **Another program can take the fast cores.** One run of 200 builders answered after 2 s and looked like
  a regression; the same release answered in 9 ms an hour later. The bench now counts what others use
  of the machine during a run and repeats one that was disturbed.
- **A stall is made up for.** With the server frozen for two seconds under 200 builders (`--pause`), the
  median answer over the run stays at 16 ms and nobody is lost.
