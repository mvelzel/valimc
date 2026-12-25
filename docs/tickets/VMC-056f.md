# VMC-056f — Where time goes, and workloads that run again

Status: In progress
Milestone: M7
Depends on: VMC-056a. Slice 056f of [VMC-098](VMC-098.md); the last of [VMC-056](VMC-056.md).

Before many players are measured ([057b](VMC-057b.md)), the server has to say which part of an
answer's time is its own, and a run has to hold all that is needed to run it again.

- **`Data.Latency`**: a histogram without locks for each stage between a packet and what the player
  sees of it: `handled` (waiting for the group, and its work), `answered`, `written`, and `view`,
  the connection's work every 50 ms. The mark that already follows every 32nd packet
  ([057a](done/VMC-057a.md)) carries the time, so nothing is sent for it. `/spark ping` prints the last
  minute, exports have it as `latency_ms`.
- **`bench/swarm`**: clients in Rust, one thread each, in a process of their own. They join, answer
  what a client must, move and act twenty times a second as the real one does, and time what comes
  back: a block action until its acknowledgement, a ping, another's swing until it is seen, the
  whole view, twenty ticks. They stand still where they lack the terrain and count that.
- **`bench/swarm.py`**: starts any 26.3 server with one `server.properties`, plays a workload, and
  keeps a record with the workload, settings, revision, host and results; `again` replays it.

Decided:

- What the clients see is what is compared. `/tick query` is the whole server's tick in vanilla and
  one group's in ValiMC, so the record keeps it as each server's own word.
- A record replays a workload from its definition, not packet by packet: the clients are the same
  for the same number, and the server's timing is what is being measured.
