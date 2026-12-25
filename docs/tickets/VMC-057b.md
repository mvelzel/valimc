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
