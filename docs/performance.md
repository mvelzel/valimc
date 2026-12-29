# Measurements

What the server costs now, how many players it carries, how it compares with other
servers, and how to measure it again. A ticket that changed a cost holds
its own before and after; this page holds the current state only.

Every number is from one development Mac (Apple M4, four fast and six slow cores, OTP 29.2.1). It
is faster per core than a small VPS, so none of them is a capacity promise. They
serve to compare revisions on the same host.

## Baseline

Taken on December 29, 2026 at 934adb213 (Minecraft 26.4.1) in the `bench` environment, one benchmark
at a time. A tick has 50 ms. Now and then the Mac runs a whole benchmark on its fast cores, which
halves the times; such a run is left out here.

### Survival groups

`bench/survival_group.exs`: real loopback sessions at view 10 and simulation 8, on
a flat surface over caves at midnight, with natural spawning, AI, physics, block
rules and durable commits. The owner's whole tick is timed, on ten schedulers.

| Workload | Mobs | Ticks | p50 | p95 | p99 | Max | Over 50 ms |
|---|---:|---:|---:|---:|---:|---:|---:|
| One player | 86–100 | 3 × 200 | 4.4–4.5 ms | 5.7–6.0 ms | 6.8–7.5 ms | 8.8 ms | 0 |
| Eight players | 297–325 | 2 × 200 | 10.5–11.2 ms | 13.2–13.5 ms | 15.5–18.7 ms | 23.6 ms | 0 |
| Village under a level 5 raid, hard, all waves | 98–134 | 12,600 | 7.2 ms | 10.7 ms | 12.3 ms | 34.5 ms | 0 |

### A generated world on two cores

`bench/tick_budget.exs`: one player at view 32 and simulation 10 in a vanilla world,
the VM limited to two normal and two dirty schedulers, as on a two-core server.
Three runs of 30 seconds each.

| | Mobs around the player | Flying at 20 blocks/s into new terrain |
|---|---:|---:|
| Ticks per second | 20.0 | 20.0 |
| Mean tick | 9.5–10.4 ms | 6.8–7.3 ms |
| p99 tick, at most | 15 ms | 20 ms |
| Loaded chunks | 3,725 | 4,918 |
| Simulated mobs | 154–157 | 40–45 |
| New chunks sent | – | 2,479 |
| Time without the player's own chunk | 0 | 0 |
| Owner's largest heap | 37 MiB | 42 MiB |

Of a tick with mobs, their turns take 2.7 ms, other work on entities 2 ms, random block ticks 1.6 ms
and spawning 1.5 ms; everything else together stays near 2 ms.

### Generation

| Workload | Result |
|---|---|
| Live, 4 × 4 regions at once with structures, all cores (`worldgen_live.exs`) | 1,024 finished chunks in 0.67–0.90 s, 1,140 to 1,530 a second |
| Terrain through carvers, one thread | 2.0–2.1 ms a chunk |
| Decoration, one thread | 0.44 ms a chunk |
| Light and final chunk, one thread | 0.22 ms a chunk |
| Teleport into new terrain at view 10 (`fresh_terrain.exs`, five hops) | first chunk after 0.05–0.12 s, all 473 after 0.66–1.03 s |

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

What 26.4.1 cost, nothing that can be measured, is in [VMC-110](tickets/done/VMC-110.md#speed).

What the work on many players won ([VMC-057b](tickets/done/VMC-057b.md)) pays for what packs and
settings added. What M5 cost is in [VMC-096](tickets/done/VMC-096.md#speed); M6 cost
4 to 8%, nearly all in entities, which since sense, push and strike over a section's border
([VMC-097c](tickets/done/VMC-097c.md)).

## Many players

`bench/swarm.py`: clients in a process of their own join a release and act twenty times a second.
Taken on December 26, 2026 at 03ef9cfe, before the work of [VMC-100](tickets/VMC-100.md): 20 players
400 blocks apart are answered in 28 ms since. The numbers are the most players for whom an answer to a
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

The same clients doing the same on five servers, one after another, on the Mac above and all its
cores, on December 28, 2026: ValiMC at 18505e280, vanilla 26.3, Paper 26.3 build 278, Folia 26.3
build 31 and Pumpkin's nightly of that day (3b66305, for 26.4, as it takes no 26.3 client). View 10,
simulation 10, 30 seconds after everyone had their view, or after four minutes. One run each, so
differences under some 10 % say nothing.

"Tick" is the mean each server states, of the busiest group or region where the world is
divided; above 50 ms a server falls behind. "Answer" is the time from a
player's block action until the server's word on it. A server that answers once a tick has 25 ms
in the middle at best; ValiMC answers when the action comes in. "Mobs shown" is what a player had
around them at the end: a server with fewer mobs had less to do. Java servers had 4 GB of heap from
the start, so their memory says little. How it was made even is in [VMC-059a](tickets/done/VMC-059a.md).

### 200 players joining at once, flat world

| | Tick | Answer, p50 / p99 | Last whole view | Cores | Memory | Mobs shown to each | Players left |
|---|---:|---:|---:|---:|---:|---:|---:|
| ValiMC | 9 ms | 0 / 11 ms | 1.3 s | 1.1 | 1.1 GB | 114 | 200 |
| Vanilla | 13 ms | 39 / 74 ms | 4.7 s | 1.4 | 3.3 GB | 90 | 200 |
| Paper | 9 ms | 35 / 59 ms | 8.5 s | 0.6 | 4.0 GB | 42 | 200 |
| Folia | 11 ms | 37 / 63 ms | 18.8 s | 0.7 | 3.8 GB | 40 | 200 |
| Pumpkin | 13 ms | 90 / 127 ms | 4.3 s | 1.7 | 0.5 GB | 160 | 200 |

### 200 players walking together, flat world

| | Tick | Answer, p50 / p99 | Last whole view | Cores | Memory | Mobs shown to each | Players left |
|---|---:|---:|---:|---:|---:|---:|---:|
| ValiMC | 11 ms | 13 / 20 ms | 1.2 s | 1.6 | 1.2 GB | 108 | 200 |
| Vanilla | 41 ms | 221 / 1376 ms | 4.2 s | 4.4 | 3.4 GB | 82 | 200 |
| Paper | 21 ms | 786 / 3146 ms | 8.2 s | 4.2 | 7.4 GB | 45 | 200 |
| Folia | 18 ms | 59 / 111 ms | 14.3 s | 2.6 | 3.8 GB | 43 | 200 |
| Pumpkin | 39 ms | 98 / 111 ms | 1.6 s | 6.3 | 0.6 GB | 168 | 200 |

What falls behind in vanilla and Paper is also the sending: twenty ticks took 5 seconds to reach half of
vanilla's clients.

### 400 players walking together, flat world

| | Tick | Answer, p50 / p99 | Last whole view | Cores | Memory | Mobs shown to each | Players left |
|---|---:|---:|---:|---:|---:|---:|---:|
| ValiMC | 30 ms | 43 / 655 ms | 1.4 s | 3.9 | 1.3 GB | 95 | 400 |
| Vanilla | stopped | – | – | – | – | – | 0 |
| Paper | stopped | – | – | – | – | – | 0 |
| Folia | 52 ms | 2.4 / 4.7 s | 31 never | 4.6 | 4.8 GB | 37 | 392 |
| Pumpkin | 870 ms | 24 / 33 s | 37.0 s | 8.0 | 0.8 GB | 157 | 395 |

Vanilla and Paper stood still for 60 seconds with 347 and 303 players in, upon which their own watchdogs
stopped them. ValiMC did 15 to 19 ticks a second near the end.

### 200 builders side by side, flat world

| | Tick | Answer, p50 / p99 | Last whole view | Cores | Memory | Mobs shown to each | Players left |
|---|---:|---:|---:|---:|---:|---:|---:|
| ValiMC | 12 ms | 6 / 53 ms | 1.3 s | 2.2 | 1.2 GB | 97 | 200 |
| Vanilla | 22 ms | 29 / 94 ms | 3.8 s | 2.7 | 3.4 GB | 133 | 200 |
| Paper | 9 ms | 28 / 37 ms | 6.5 s | 1.2 | 4.0 GB | 20 | 200 |
| Folia | 19 ms | 63 / 78 ms | 14.9 s | 1.6 | 3.8 GB | 28 | 200 |
| Pumpkin | 14 ms | 70 / 119 ms | 2.0 s | 1.5 | 0.6 GB | 185 | 200 |

### 20 players 400 blocks apart, generated world, midnight

| | Tick | Answer, p50 / p99 | Last whole view | Cores | Memory | Mobs shown to each | Players left |
|---|---:|---:|---:|---:|---:|---:|---:|
| ValiMC | 26 ms | 16 / 28 ms | 14.4 s | 1.6 | 1.4 GB | 146 | 20 |
| Vanilla | 53 ms | 78 / 131 ms | 3 never | 1.3 | 4.5 GB | 154 | 20 |
| Paper | 28 ms | 70 / 78 ms | 52.7 s | 0.7 | 4.8 GB | 114 | 20 |
| Folia | 29 ms | 43 / 55 ms | 50.9 s | 0.7 | 4.6 GB | 115 | 20 |
| Pumpkin | 36 ms | 94 / 147 ms | 15.7 s | 0.9 | 1.2 GB | 154 | 20 |

### 50 players 400 blocks apart, generated world, midnight

| | Tick | Answer, p50 / p99 | Last whole view | Cores | Memory | Mobs shown to each | Players left |
|---|---:|---:|---:|---:|---:|---:|---:|
| ValiMC | 57 ms | 82 / 123 ms | 29.5 s | 3.1 | 2.3 GB | 143 | 50 |
| Vanilla | 87 ms | 139 / 221 ms | 50 never | 2.1 | 4.5 GB | 163 | 50 |
| Paper | 69 ms | 106 / 156 ms | 114.9 s | 1.4 | 4.8 GB | 113 | 50 |
| Folia | 71 ms | 111 / 164 ms | 114.6 s | 1.4 | 4.5 GB | 114 | 50 |
| Pumpkin | 101 ms | 254 / 344 ms | 37.8 s | 1.2 | 2.5 GB | 150 | 50 |

Nobody keeps twenty ticks a second here: ValiMC does 17, Folia and Paper 14, vanilla 12 and Pumpkin
10. ValiMC had a large and a small group in this run and states 27 ms over both; the 57 is the large one's.
In another run, with all in one group, it stated 57.5. Folia had everyone in one region too.

### 20 players 2,000 blocks apart, generated world, midnight

| | Tick | Answer, p50 / p99 | Last whole view | Cores | Memory | Mobs shown to each | Players left |
|---|---:|---:|---:|---:|---:|---:|---:|
| ValiMC | 3 ms | 0 / 2 ms | 12.4 s | 1.3 | 1.6 GB | 134 | 20 |
| Vanilla | 52 ms | 78 / 147 ms | 20 never | 2.3 | 4.4 GB | 148 | 20 |
| Paper | 29 ms | 74 / 82 ms | 70.5 s | 0.7 | 4.7 GB | 120 | 20 |
| Folia | 8 ms | 43 / 61 ms | 63.8 s | 0.7 | 4.5 GB | 113 | 20 |
| Pumpkin | 35 ms | 123 / 131 ms | 25.3 s | 0.9 | 1.9 GB | 147 | 20 |

Here every player is a group of their own, which is what ValiMC is built for; 99 of 100 of its ticks took
less than 4.4 ms. Folia's busiest region had six players.

### 20 players flying into new terrain, 400 blocks apart

| | Tick | Answer, p50 / p99 | Last whole view | Cores | Memory | Mobs shown to each | Players left |
|---|---:|---:|---:|---:|---:|---:|---:|
| ValiMC | 26 ms | 20 / 43 ms | 11.0 s | 2.3 | 2.3 GB | 38 | 20 |
| Vanilla | 25 ms | 66 / 188 ms | 13 never | 3.7 | 4.5 GB | 38 | 20 |
| Paper | 36 ms | 61 / 86 ms | 53.7 s | 2.2 | 4.8 GB | 20 | 20 |
| Folia | 34 ms | 51 / 86 ms | 55.6 s | 2.1 | 4.6 GB | 20 | 20 |
| Pumpkin | 24 ms | 94 / 115 ms | 16.9 s | 2.0 | 1.2 GB | 51 | 20 |

### 200 players walking together, 20 of whom read 20 kB a second

Taken on December 26 with older builds of ValiMC (03ef9cfe) and Pumpkin, and not repeated since.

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

### What the others lack

- **Vanilla** lacks nothing; it is the measure.
- **Paper and Folia** change some of vanilla on purpose. By default a mob some 30 blocks from any
  player hardly acts, and players were shown half as many mobs or fewer on flat ground, and three
  quarters in a generated world. Folia also refuses `/scoreboard`, `/team`, `/function`, `/datapack`,
  `/reload`, `/data`, `/tag`, `/schedule`, `/bossbar`, `/trigger`, `/loot`, `/item`, `/clone` and
  `/spreadplayers`.
- **Pumpkin** is in early development. It threw nobody out for a "Wrong teleport" any more, as it did
  on December 26. In a crowd it had monsters by day, so its players were shown half as many mobs again.
- **SteelMC** is in early development too. On December 26 its only mobs were the animals that came with
  the terrain and `/tp` left 197 of 200 builders where they were, so it is no longer compared.
- **ValiMC** runs no Java plugins or mods. What it does differently from vanilla is in
  [compatibility](compatibility.md).

In each of these shapes ValiMC's middle answer is the soonest and everyone has their view first, and it is
the only one that keeps 400 players in one place. Its tick is the shortest or within the noise of the
shortest, except among builders, where Paper's is shorter with a fifth of the mobs. It is behind in two
things. Paper and Folia need half to three quarters of its processor time when players stand still, build
or are apart, and Pumpkin less than ValiMC when they build, are apart or fly. And Pumpkin needs about half
the memory, except with players apart in a generated world, where the two are level.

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
