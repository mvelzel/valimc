# Measurements

What the server costs now, how many players it carries, how it compares with other
servers, and how to measure it again. A ticket that changed a cost holds
its own before and after; this page holds the current state only.

Every number is from one development Mac (Apple M4, four fast and six slow cores, OTP 29.2.1). It
is faster per core than a small VPS, so none of them is a capacity promise. They
serve to compare revisions on the same host.

## Baseline

Taken on December 26, 2026 at 03ef9cfe (the end of M7) in the `bench` environment, one benchmark
at a time at a load average of 1 to 6. A tick has 50 ms.

### Survival groups

`bench/survival_group.exs`: real loopback sessions at view 10 and simulation 8, on
a flat surface over caves at midnight, with natural spawning, AI, physics, block
rules and durable commits. The owner's whole tick is timed, on ten schedulers.

| Workload | Mobs | Ticks | p50 | p95 | p99 | Max | Over 50 ms |
|---|---:|---:|---:|---:|---:|---:|---:|
| One player | 88–100 | 4 × 200 | 6.0–6.2 ms | 8.0–8.2 ms | 8.6–9.8 ms | 9.9 ms | 0 |
| Eight players | 292–330 | 3 × 200 | 10.9–11.6 ms | 14.2–15.3 ms | 15.7–16.4 ms | 18.7 ms | 0 |
| Village under a level 5 raid, hard, all waves | 110–116 | 11,660 | 10.0 ms | 13.6 ms | 15.4 ms | 22.8 ms | 0 |

### A generated world on two cores

`bench/tick_budget.exs`: one player at view 32 and simulation 10 in a vanilla world,
the VM limited to two normal and two dirty schedulers, as on a two-core server.
Three runs of 30 seconds each.

| | Mobs around the player | Flying at 20 blocks/s into new terrain |
|---|---:|---:|
| Ticks per second | 20.0 | 20.0 |
| Mean tick | 10.8–12.1 ms | 6.1–6.4 ms |
| p99 tick, at most | 20 ms | 30 ms |
| Loaded chunks | 3,725 | 4,918–5,046 |
| Simulated mobs | 162–163 | 42–47 |
| New chunks sent | – | 2,518–2,522 |
| Time without the player's own chunk | 0 | 0 |
| Owner's largest heap | 167–361 MiB | 167 MiB |

Of a tick with mobs, their turns take 4 ms, other work on entities and block ticks 2.5 ms each and
spawning 1.5 ms; everything else together stays near 2 ms.

### Generation

| Workload | Result |
|---|---|
| Live, 4 × 4 regions at once with structures, all cores (`worldgen_live.exs`) | 1,024 finished chunks in 1.32–1.39 s, about 750 a second |
| Terrain through carvers, one thread | 2.2 ms a chunk (December 28, 14113499) |
| Decoration, one thread | 0.70 ms a chunk |
| Light and final chunk, one thread | 0.22 ms a chunk |
| Teleport into new terrain at view 10 (`fresh_terrain.exs`, five hops) | first chunk after 0.05–0.11 s, all 473 after 0.77–1.03 s |

### What M7 cost

The server before M7 (65a7cc72) and after, in alternating runs on the same day, three or more of
each and one of the raid and of generation:

| | Before | After |
|---|---:|---:|
| One player, median tick | 6.1–7.0 ms | 6.0–6.2 ms |
| Eight players, median tick | 11.2–11.4 ms | 10.9–11.6 ms |
| Raid, median tick | 9.6 ms | 10.0 ms |
| Mobs in a generated world, mean tick | 11.3–12.5 ms | 10.8–12.1 ms |
| Flying into new terrain, mean tick | 7.6–8.1 ms | 6.1–6.4 ms |
| Teleport into new terrain, whole view | 0.86–1.18 s | 0.77–1.03 s |
| 1,024 chunks at once | 1.31–1.38 s | 1.32–1.39 s |

What the work on many players won ([VMC-057b](tickets/done/VMC-057b.md)) pays for what packs and
settings added. What M5 cost is in [VMC-096](tickets/done/VMC-096.md#speed); M6 cost
4 to 8%, nearly all in entities, which since sense, push and strike over a section's border
([VMC-097c](tickets/done/VMC-097c.md)).

## Many players

`bench/swarm.py`: clients in a process of their own join a release and act twenty times a second.
Taken on December 26, 2026 at 03ef9cfe. The numbers are the most players for whom an answer to a
block action took under 50 ms at the 99th percentile; counts were tried in steps, and
[VMC-057b](tickets/done/VMC-057b.md) has the next one up.

| What they do | All ten cores | Two cores |
|---|---:|---:|
| Join at once and stand | 400 (none more tried) | 200 (none more tried) |
| Walk together in one place | 200 | 100 |
| Build side by side | 250 | 100 |
| 400 blocks apart, 150 mobs around each | 10 | 10 |
| 2,000 blocks apart, 150 mobs around each | 40 | 10 (none more tried) |
| Fly into new terrain at 10 blocks/s, 400 apart | 10 | 10 |

Past that the server answers later and keeps everyone and everything they did. Players a few
hundred blocks apart are the weakest shape: their loaded terrain touches, so one group of sections
and one main process carries them all.

## Compared with other servers

The same clients doing the same on six servers for 26.3, one after another, on the Mac above and
all its cores: view 10, simulation 10, 30 seconds after everyone had their view. "Answer" is the time from
a player's block action until the server's word on it. A server that answers once a tick has 25 ms
in the middle at best; ValiMC answers when the action comes in. "Mobs shown" is what a player had
around them at the end: a server with fewer mobs had less to do. Java servers had 4 GB of heap from
the start, so their memory says little. How it was made even is in [VMC-059a](tickets/done/VMC-059a.md).

### 200 players walking together, flat world

| | Last whole view | Answer, p50 / p99 | Cores | Memory | Mobs shown to each | Players left |
|---|---:|---:|---:|---:|---:|---:|
| ValiMC | 1.2 s | 5 / 30 ms | 3.7 | 1.2 GB | 108 | 200 |
| Vanilla | 4.0 s | 172 / 983 ms | 5.0 | 3.4 GB | 99 | 200 |
| Paper | 11.0 s | 754 / 4719 ms | 4.4 | 6.6 GB | 45 | 200 |
| Folia | 14.3 s | 51 / 127 ms | 2.6 | 3.9 GB | 38 | 200 |
| SteelMC | 0.9 s | 37 / 37 ms | 0.5 | 0.2 GB | 0 | 200 |
| Pumpkin | 1.5 s | 106 / 119 ms | 5.2 | 0.7 GB | 119 | 178 |

Half of vanilla's ticks take 33 ms or less and Paper's 18; what falls behind is the sending.
Twenty ticks took 3.4 seconds to reach vanilla's clients.

### 200 builders side by side, flat world

| | Last whole view | Answer, p50 / p99 | Cores | Memory | Mobs shown to each | Players left |
|---|---:|---:|---:|---:|---:|---:|
| ValiMC | 1.3 s | 8 / 53 ms | 2.3 | 1.3 GB | 101 | 200 |
| Vanilla | 4.0 s | 43 / 102 ms | 2.6 | 3.4 GB | 140 | 200 |
| Paper | 6.5 s | 39 / 49 ms | 1.3 | 4.1 GB | 27 | 200 |
| Folia | 16.1 s | 24 / 86 ms | 1.6 | 3.9 GB | 27 | 200 |
| SteelMC | 1.0 s | 16 / 26 ms | 0.4 | 0.2 GB | 0 | 200 |
| Pumpkin | 0.8 s | 86 / 94 ms | 1.5 | 0.6 GB | 138 | 199 |

### 200 players joining at once, flat world

| | Last whole view | Answer, p50 / p99 | Cores | Memory | Mobs shown to each | Players left |
|---|---:|---:|---:|---:|---:|---:|
| ValiMC | 1.8 s | 0 / 11 ms | 1.3 | 1.4 GB | 78 | 200 |
| Vanilla | 4.6 s | 37 / 74 ms | 1.4 | 3.3 GB | 93 | 200 |
| Paper | 8.3 s | 33 / 59 ms | 0.6 | 4.0 GB | 42 | 200 |
| Folia | 18.7 s | 39 / 66 ms | 0.7 | 3.8 GB | 44 | 200 |
| SteelMC | 1.0 s | 28 / 53 ms | 0.4 | 0.2 GB | 0 | 200 |
| Pumpkin | 3.9 s | 82 / 111 ms | 0.7 | 1.0 GB | 121 | 128 |

### 200 players walking together, 20 of whom read 20 kB a second

| | Last whole view | Answer, p50 / p99 | Cores | Memory | Mobs shown to each | Players left |
|---|---:|---:|---:|---:|---:|---:|
| ValiMC | 1.1 s | 5 / 27 ms | 3.3 | 1.1 GB | 104 | 180 |
| Vanilla | 18.9 s | 119 / 475 ms | 4.9 | 5.0 GB | 93 | 198 |
| Paper | 28.1 s | 39 / 53 ms | 0.4 | 8.3 GB | – | 18 |
| Folia | 28.5 s | 61 / 39846 ms | 2.3 | 8.5 GB | 46 | 199 |
| SteelMC | – | – | 0.4 | 0.2 GB | 0 | 200 |
| Pumpkin | 0.9 s | 106 / 115 ms | 3.2 | 0.6 GB | 125 | 130 |

Paper kept what the slow ones had not read until its 4 GB of network memory was full, and then
lost nearly everyone. Folia and vanilla kept them and stalled others. ValiMC lets a client go that
stays too far behind, here all twenty.

### 20 players 400 blocks apart, generated world, midnight

| | Last whole view | Answer, p50 / p99 | Cores | Memory | Mobs shown to each | Players left |
|---|---:|---:|---:|---:|---:|---:|
| ValiMC | 28.8 s | 51 / 94 ms | 1.5 | 2.2 GB | 154 | 20 |
| Vanilla | 59.5 s | 78 / 94 ms | 1.1 | 4.5 GB | 164 | 20 |
| Paper | 37.1 s | 37 / 49 ms | 0.5 | 4.8 GB | 119 | 20 |
| Folia | 37.2 s | 70 / 78 ms | 0.6 | 4.6 GB | 121 | 20 |

Paper does this best. A tick of ValiMC's one group takes 46 of the 50 ms there are,
vanilla's 36 and Paper's 22.

### 20 players 2,000 blocks apart, generated world, midnight

| | Last whole view | Answer, p50 / p99 | Cores | Memory | Mobs shown to each | Players left |
|---|---:|---:|---:|---:|---:|---:|
| ValiMC | 21.2 s | 0 / 1 ms | 2.6 | 3.5 GB | 143 | 20 |
| Vanilla | 19 of 20 never | 82 / 164 ms | 2.1 | 4.5 GB | 157 | 20 |
| Paper | 64.8 s | 37 / 82 ms | 0.7 | 4.8 GB | 113 | 20 |
| Folia | 64.6 s | 37 / 59 ms | 0.7 | 4.6 GB | 113 | 20 |

Here every player is a group of their own, which is what ValiMC is built for. It costs three to four
times the processor time of Paper and Folia, with a quarter more mobs, all of them awake.

### 20 players flying into new terrain, 400 blocks apart

| | Last whole view | Answer, p50 / p99 | Cores | Memory | Mobs shown to each | Players left |
|---|---:|---:|---:|---:|---:|---:|
| ValiMC | 41.6 s | 61 / 111 ms | 3.0 | 2.9 GB | 38 | 20 |
| Vanilla | 13 of 20 never | 43 / 131 ms | 3.3 | 4.5 GB | 49 | 20 |
| Paper | 54.5 s | 51 / 78 ms | 2.1 | 4.8 GB | 20 | 20 |
| Folia | 53.8 s | 74 / 98 ms | 2.1 | 4.6 GB | 20 | 20 |

ValiMC falls behind here: its group needs 57 ms a tick and does 15 to 17 a second, where Paper
needs 34 and vanilla 29. It generates the terrain fastest.

### The newest Pumpkin

Pumpkin moves fast, so it was measured again on December 28, 2026: its 7a8734e, for 26.4, against
ValiMC at 14113499, in turns on a quiet machine. Nobody was thrown out. The crowds are one run each,
the last row the medians of three; a tick is the mean each server states.

| | | Tick | Answer, p50 / p99 | Last whole view | Cores | Memory |
|---|---|---:|---:|---:|---:|---:|
| 100 walking together | ValiMC | 7 ms | 1 / 7 ms | 1.2 s | 1.2 | 0.8 GB |
| | Pumpkin | 15 ms | 102 / 111 ms | 1.6 s | 2.4 | 0.4 GB |
| 200 walking together | ValiMC | 12 ms | 3 / 18 ms | 1.2 s | 1.9 | 1.2 GB |
| | Pumpkin | 39 ms | 115 / 123 ms | 1.7 s | 6.4 | 0.6 GB |
| 400 walking together | ValiMC | 23 ms | 98 / 238 ms | 2.1 s | 4.2 | 1.2 GB |
| | Pumpkin | 841 ms | 22 / 30 s | 34.5 s | 8.0 | 0.9 GB |
| 50, 400 blocks apart | ValiMC | 66 ms | 98 / 164 ms | 39.0 s | 2.6 | 3.0 GB |
| | Pumpkin | 105 ms | 262 / 360 ms | 44.1 s | 1.2 | 2.6 GB |

Twice the crowd costs ValiMC twice the tick or less. Part of the gap in a crowd is that Pumpkin also
had monsters there by day: a player was shown 160 to 180 mobs, and 90 to 105 on ValiMC. Apart they were
shown as many. Pumpkin needs less of the processor when players are apart, and less memory; with 50
apart that gap has closed since, as ValiMC then needed 2.4 GB in one run where the same build before
it needed 3.3. The tables above are older and show both slower than they are.

### What the others lack

- **Vanilla** lacks nothing; it is the measure.
- **Paper and Folia** change some of vanilla on purpose. By default a mob some 30 blocks from any
  player hardly acts, and players were shown half as many mobs or fewer on flat ground, and three
  quarters in a generated world. Folia also refuses `/scoreboard`, `/team`, `/function`, `/datapack`,
  `/reload`, `/data`, `/tag`, `/schedule`, `/bossbar`, `/trigger`, `/loot`, `/item`, `/clone` and
  `/spreadplayers`.
- **SteelMC** is in early development. The only mobs were the animals that came with the terrain,
  and `/tp` left 197 of 200 builders where they were, so its low numbers are for a crowd that stands
  at the spawn. It is not in the tables of the generated world for that reason: 17 to 20 of its 20
  players never got to their places.
- **Pumpkin** is in early development. It threw players out for a "Wrong teleport" with the same
  clients that every other server accepted: 69 of 200 while joining, 22 walking, 50 beside slow
  readers. In the generated world it brought hardly any player a whole view (none, 6 and 1 of 20), and
  they stood without terrain most of the time, so it is not in those tables either.
- **ValiMC** runs no Java plugins or mods. What it does differently from vanilla is in
  [compatibility](compatibility.md).

In these runs ValiMC answered soonest of the servers that simulate the whole game when many stand
together and when players are far apart. A few hundred blocks apart Paper is ahead, and Paper needs
less of the processor nearly everywhere.

## Matched work in the generator

The same work, seed and thread count in each server. They date from the ticket
named, before later improvements to ValiMC, and were taken on a busier machine,
so they compare within a row and not with the baseline above.

| Work, per chunk on one thread | ValiMC | Vanilla | Pumpkin |
|---|---:|---:|---:|
| Climate and biomes ([VMC-023](tickets/done/VMC-023.md)) | 0.22 ms | 0.39 ms | – |
| Noise fill with aquifers ([VMC-024](tickets/done/VMC-024.md)) | 2.5–2.8 ms | 3.6 ms | 2.4–2.5 ms |
| Terrain through carvers (VMC-024) | 5.7–5.9 ms | – | 5.7–5.9 ms |
| Decoration ([VMC-025](tickets/done/VMC-025.md)) | 0.78 ms | 2.4–2.7 ms | 0.83 ms |
| Structure starts (VMC-025) | 0.05 ms | 0.11–0.12 ms | 0.37–0.44 ms |

Using all cores, ValiMC finished 292 chunks a second against Pumpkin's 395 in
October (VMC-025). That comparison has not been repeated since, so today's 760
says nothing about Pumpkin's.

## Measuring

```sh
export MIX_ENV=bench
python3 scripts/heavy.py --measure mix run --no-start bench/survival_group.exs WORLD OUT.json 1|8|raid [TICKS]
python3 scripts/heavy.py --measure mix run --no-start bench/tick_budget.exs prepare TEMPLATE
python3 scripts/heavy.py --measure elixir --erl "+S 2:2 +SDcpu 2:2" -S mix run --no-start \
  bench/tick_budget.exs run TEMPLATE OUT.json mobs|explore 30
VALIMC_PORT=0 python3 scripts/heavy.py --measure mix run bench/worldgen_live.exs OUT.json 4 3
```

- The `bench` environment has the release's full Rust profile; dev and test builds
  do not.
- One benchmark at a time on a quiet machine. Two side by side measure each other.
- Each file in `bench/` explains its workload and arguments at its top. Reports
  record the revision, the schedulers and the machine's load. Keep the raw files
  outside the tree and put the conclusion in the ticket.
- A change made for speed stays only when a before and after on the same host,
  in alternating runs, shows the gain.
- `tick_budget.exs` takes `PROFILE=stacks`, `PROFILE_EVERY=1`, `HEAP=1` and
  `GCTRACE=1` to find where time and memory go
  ([VMC-081a](tickets/done/VMC-081a.md)). `bench/tick_budget.Dockerfile` runs it on
  Linux; pin it with `--cpuset-cpus=0,1`, because a `--cpus` quota throttles
  every thread alike.
- `bench/swarm.py` joins many clients from a process of their own to a real server, ValiMC or
  another, in shapes from a crowd to explorers (`list`). Each run leaves a record in
  `bench/results/swarm/` that `again` plays once more. What the clients saw compares servers;
  each server's own ticks do not mean the same.
