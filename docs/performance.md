# Measurements

What the server costs now, how it compares with vanilla and Pumpkin where the
work was matched, and how to measure it again. A ticket that changed a cost holds
its own before and after; this page holds the current state only.

Every number is from one development Mac (Apple M4, four fast and six slow cores, OTP 29.1.1). It
is faster per core than a small VPS, so none of them is a capacity promise. They
serve to compare revisions on the same host.

## Baseline

Taken on December 23, 2026 at 4e2a09cc in the `bench` environment, one benchmark
at a time at a load average of 2 to 4. A tick has 50 ms.

### Survival groups

`bench/survival_group.exs`: real loopback sessions at view 10 and simulation 8, on
a flat surface over caves at midnight, with natural spawning, AI, physics, block
rules and durable commits. The owner's whole tick is timed, on ten schedulers.

| Workload | Mobs | Ticks | p50 | p95 | p99 | Max | Over 50 ms |
|---|---:|---:|---:|---:|---:|---:|---:|
| One player | 93 | 600 | 5.6 ms | 7.4 ms | 9.0 ms | 11.3 ms | 0 |
| Eight players | 298 | 600 | 9.1 ms | 13.1 ms | 15.9 ms | 23.4 ms | 0 |
| Village under a level 5 raid, hard, all waves | 114–132 | 12,780 | 9.4 ms | 13.0 ms | 14.9 ms | 29.0 ms | 0 |

### A generated world on two cores

`bench/tick_budget.exs`: one player at view 32 and simulation 10 in a vanilla world,
the VM limited to two normal and two dirty schedulers, as on a two-core server.
Two runs of 30 seconds each; both are shown.

| | Mobs around the player | Flying at 20 blocks/s into new terrain |
|---|---:|---:|
| Ticks per second | 20.0, 20.0 | 20.0, 20.0 |
| Mean tick | 10.7, 10.4 ms | 6.6, 6.6 ms |
| p99 tick, at most | 30, 30 ms | 20, 20 ms |
| Loaded chunks | 3,725 | about 5,000 |
| Simulated mobs | 172, 167 | 43, 50 |
| New chunks sent | – | 2,544, 2,543 |
| Time without the player's own chunk | 0 | 0 |
| Owner's largest heap | 167 MiB | 167 MiB |

Of a tick with mobs, entities take 5 to 6 ms, block ticks 2 ms and spawning 1.2 to
1.5 ms; everything else together stays under 2 ms.

### Generation

| Workload | Result |
|---|---|
| Live, 4 × 4 regions at once with structures, all cores (`worldgen_live.exs`) | 1,024 finished chunks in 1.31–1.47 s, about 730 a second |
| Terrain through carvers, one thread | 3.5 ms a chunk |
| Decoration, one thread | 0.69 ms a chunk |
| Light and final chunk, one thread | 0.18 ms a chunk |
| Teleport into new terrain at view 10 (`fresh_terrain.exs`, five hops) | first chunk after 0.10 s (0.41 s on the first hop), all 473 after 0.87–1.16 s |

## Matched comparisons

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
October (VMC-025). That comparison has not been repeated since, so today's 730
says nothing about Pumpkin's. No survival workload has been matched against
another server yet: nothing here supports a claim to be the fastest.

## Measuring

```sh
export MIX_ENV=bench
python3 scripts/heavy.py mix run --no-start bench/survival_group.exs WORLD OUT.json 1|8|raid [TICKS]
python3 scripts/heavy.py mix run --no-start bench/tick_budget.exs prepare TEMPLATE
python3 scripts/heavy.py elixir --erl "+S 2:2 +SDcpu 2:2" -S mix run --no-start \
  bench/tick_budget.exs run TEMPLATE OUT.json mobs|explore 30
VALIMC_PORT=0 python3 scripts/heavy.py mix run bench/worldgen_live.exs OUT.json 4 3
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
- `bench/load.py` drives many scripted connections over a flat world. It tests
  connections, visibility and movement, not survival.
