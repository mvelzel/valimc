# VMC-059a — The same work on six servers

Status: Done
Milestone: M7
Depends on: [VMC-057b](VMC-057b.md). Slice 059a of [VMC-098](../VMC-098.md).

What the same players doing the same things cost ValiMC, vanilla 26.3, Paper, Folia, SteelMC and
Pumpkin on one computer, and what each of them does not do.

Done when `docs/performance.md` holds a table for each shape with what the clients saw, the
processor time and memory, the place each server falls behind, and beside it what a server lacks
that makes its number mean less.

## How it is measured

- `bench/swarm.py` starts each server in a new folder with one `server.properties`, joins the same
  clients in the same order and lets them do the same. What the clients see is compared; what a
  server says of its own ticks is kept beside it, and is not the same thing everywhere: ValiMC and
  Folia tick a group of the world, the others the whole of it.
- Everyone's own place is the same in every server (`--places`), as Folia has no `spreadplayers`.
- The entities each server had are counted by the clients and by the server where it can: a server
  with fewer mobs has less to do.
- Java servers get 4 GB and their own default flags. SteelMC and Pumpkin only take part in the
  shapes they can do.
- The versions are the newest for 26.3 in December 2026: Paper build 278, Folia build 31, and
  SteelMC and Pumpkin as published then.
- Minecraft's EULA was accepted by the owner of the computer for these servers, which only answer on
  the computer itself.

## Result

The tables, where each server falls behind and what each lacks are in
[measurements](../../performance.md#compared-with-other-servers). In short:

- ValiMC answers soonest where many stand together (200 walking: 5 ms in the median, 30 at the 99th
  percentile; Folia 51 and 127, vanilla 172 and 983) and where players are far apart (1 ms; Folia
  59, Paper 82).
- Paper is ahead with 20 players 400 blocks apart (49 against 94 ms) or flying there into new terrain
  (78 against 111), and uses the least processor time of the four in most shapes.
- SteelMC and Pumpkin did not hold every shape, so their numbers are not the same work.

Each server ran each shape once, vanilla, Paper and Folia the crowds twice, a day apart, with the
same order between them.
