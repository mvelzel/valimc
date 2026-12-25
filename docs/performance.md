# Measurements

What the server costs now, how it compares with vanilla and Pumpkin where the
work was matched, and how to measure it again. A ticket that changed a cost holds
its own before and after; this page holds the current state only.

Every number is from one development Mac (Apple M4, four fast and six slow cores, OTP 29.2.1). It
is faster per core than a small VPS, so none of them is a capacity promise. They
serve to compare revisions on the same host.

## Baseline

Taken on December 25, 2026 at 65a7cc72 (M6 complete) in the `bench` environment, one benchmark
at a time at a load average of 2 to 5. A tick has 50 ms.

### Survival groups

`bench/survival_group.exs`: real loopback sessions at view 10 and simulation 8, on
a flat surface over caves at midnight, with natural spawning, AI, physics, block
rules and durable commits. The owner's whole tick is timed, on ten schedulers.

| Workload | Mobs | Ticks | p50 | p95 | p99 | Max | Over 50 ms |
|---|---:|---:|---:|---:|---:|---:|---:|
| One player | 91–93 | 3 × 200 | 6.8–6.9 ms | 8.3–8.8 ms | 8.8–11.1 ms | 12.4 ms | 0 |
| Eight players | 308–318 | 3 × 200 | 10.6–11.1 ms | 13.8–13.9 ms | 14.7–15.4 ms | 17.6 ms | 0 |
| Village under a level 5 raid, hard, all waves | 99–110 | 12,040 | 9.8 ms | 12.8 ms | 14.2 ms | 24.9 ms | 0 |

### A generated world on two cores

`bench/tick_budget.exs`: one player at view 32 and simulation 10 in a vanilla world,
the VM limited to two normal and two dirty schedulers, as on a two-core server.
Three runs of 30 seconds each.

| | Mobs around the player | Flying at 20 blocks/s into new terrain |
|---|---:|---:|
| Ticks per second | 20.0 | 20.0 |
| Mean tick | 10.7–10.8 ms | 7.8–7.9 ms |
| p99 tick, at most | 30 ms | 30 ms |
| Loaded chunks | 3,725 | 4,918 |
| Simulated mobs | 160–164 | 43–47 |
| New chunks sent | – | 2,519–2,526 |
| Time without the player's own chunk | 0 | 0 |
| Owner's largest heap | 167 MiB | 167 MiB |

Of a tick with mobs, entities take 6 ms, block ticks 2 to 3 ms and spawning 1 ms;
everything else together stays near 2 ms.

### Generation

| Workload | Result |
|---|---|
| Live, 4 × 4 regions at once with structures, all cores (`worldgen_live.exs`) | 1,024 finished chunks in 1.32–1.37 s, about 760 a second |
| Terrain through carvers, one thread | 3.6 ms a chunk |
| Decoration, one thread | 0.69 ms a chunk |
| Light and final chunk, one thread | 0.22 ms a chunk |
| Teleport into new terrain at view 10 (`fresh_terrain.exs`, five hops) | first chunk after 0.05–0.11 s, all 473 after 0.87–1.28 s |

### What M6 cost

The server before M6 (ab46bb55) and after, in alternating runs on the same day, three of
each and one of the raid:

| | Before | After |
|---|---:|---:|
| One player, mean tick | 6.3–6.5 ms | 6.8–6.9 ms |
| Eight players, mean tick | 10.0–10.2 ms | 10.6–11.0 ms |
| Raid, mean tick | 9.3 ms | 9.6 ms |
| Mobs in a generated world, mean tick | 10.0–10.4 ms | 10.7–10.8 ms |
| Flying into new terrain, mean tick | 7.2–7.4 ms | 7.8–7.9 ms |
| Teleport into new terrain, whole view | 0.87–1.23 s | 0.87–1.28 s |

That is 4 to 8%, nearly all of it in entities: mobs now sense, push and strike over a
section's border ([VMC-097c](tickets/done/VMC-097c.md)), and what lies or flies meets the
blocks it passes. What M5 cost is in [VMC-096](tickets/done/VMC-096.md#speed).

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
October (VMC-025). That comparison has not been repeated since, so today's 760
says nothing about Pumpkin's. No survival workload has been matched against
another server yet: nothing here supports a claim to be the fastest.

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
