# Development workflow

Read [AGENTS.md](../AGENTS.md), the [roadmap](roadmap.md) and the active ticket.
`python3 scripts/tickets.py` lists the open tickets, `--all TEXT` finds any by title.
Feature evidence belongs in the ticket.

## One slice at a time

1. Write or update the ticket from [the template](tickets/TEMPLATE.md): behavior,
   ownership, acceptance criteria and, for player-visible work, the client scenario
   that the milestone handoff will include.
2. Establish vanilla behavior from pinned codecs/behavior and generated data.
   Record reference revisions and tradeoffs in the ticket.
3. Implement original, bounded code. Test changed behavior and failure boundaries.
4. Run targeted checks, review the diff and commit.

## Checks

Choose the smallest check that covers the change. There are four tiers:

| When | Run |
|---|---|
| Commit | The tests of the changed modules (named files or `mix test --stale`), `cargo test -p <crate>` and `cargo clippy --all-targets` for changed Rust, `check_vanilla.py --changed`, `audit_public_tree.py` |
| Finished parent ticket | The full suite: `scripts/run_tests.py` |
| Milestone | The full suite, every stage (`check_vanilla.py`) and a production release |
| Version bump, extractor change | Every stage with `--regen` |

A commit of docs or tickets alone needs only `scripts/audit_public_tree.py`, which
includes the docs lint.

`scripts/run_tests.py` runs the full suite in under a minute: it packs the test
files into up to six partitions (`--partitions N`) by the durations of earlier runs, each
in its own BEAM with its own temporary directory, ports and failure manifest,
prints every failure once and exits non-zero unless every partition passed and
reported each file it was given. It takes paths, and options for `mix test` after
`--`. Partitions share a host, so a test may not depend on a wall-clock deadline or
on a fixed port. Plain `mix test` runs the same tests in one BEAM.

Heavy commands go through `scripts/heavy.py`, which runs one of them on the
host at a time (across every checkout and worktree) at low priority and queues the
rest; `--status` shows who holds the slot. Two at once overbook ten cores: both take
longer, and tests that wait for the server fail. Start them in the background and
keep working; read the result instead of running them again.

Whatever else runs the server, a profile, a trace or a script goes through
`scripts/bounded.py`, which kills all of a command's processes once they take more than a
quarter of the host's memory together (`VALIMC_MEMORY` gigabytes), and says at the end what
they took in memory and processor time. The scripts above guard what they start in the same
way, and in tests a process with a heap of a gigabyte is killed. Look at those numbers: a test file
takes about 0.4 GB and 4 s of processor time, one scene with plugins 0.9 GB and 5 s.
To repeat a test that sometimes fails, use `mix test --repeat-until-failure N FILE:LINE`,
which starts the server once. A trace counts calls (`:call_count`, `mix profile.tprof`) or
has the `:arity` flag: otherwise each message holds a copy of all arguments, a section's
whole state among them.

```sh
python3 scripts/heavy.py python3 scripts/run_tests.py
python3 scripts/heavy.py python3 scripts/check_vanilla.py
python3 scripts/heavy.py --status
python3 scripts/bounded.py mix run --no-start SCRIPT
```

Dev and test builds compile the NIF without LTO, in parallel and incrementally,
into `native/target/fast`, so a Rust change rebuilds in seconds. Releases and
benchmarks (`MIX_ENV=bench`) keep the full release profile in separate
`native/target/prod` and `native/target/bench` directories.
Every build but a release has the crate's `parity` feature: the oracle and
benchmark NIFs that `scripts/check_*.exs` and `bench/` call.

The project's native compiler copies Cargo's artifact directly into that Mix
build's physical `priv` assets, with an environment-specific loader filename.
It never writes the source `priv/native` path. Rustler loads that private library;
a later build in another environment cannot replace it. Private oracle builds
also hold physical data assets; `build_embedded` is not an asset-copy switch in
the pinned Elixir version.

```sh
mix format --check-formatted lib/valimc/physics/pose_fit.ex test/pose_fit_test.exs
mix test test/pose_fit_test.exs
mix test --stale
```

`mix test --stale` runs only tests whose dependencies changed since the last stale
run. Untrusted-input decoders get StreamData properties (`test/codec_property_test.exs`;
`STREAM_RUNS=5000` for a deeper run). Micro-benchmarks use Benchee (`bench/*.exs`);
scenario benchmarks of a running server stay custom. Each test run uses a private
temporary directory.

Tests that start region owners or player stores run `async: true` with unique
region keys: `Valimc.TestScope.isolate/2` gives the owners of those keys (and
player UUIDs) a private world path or simulation toggle, read through
`Valimc.config/2`, instead of changing app env. Cleanup uses `TestScope.kill/1`,
since a graceful `terminate_child` holds the shared supervisor. Modules stay
`async: false` when they saturate a global worker pool, assert global `Metrics`
or owner counts, assert production latency deadlines, change global clock state,
or drive sockets; the comment under `use ExUnit.Case` says which. When only a few
tests touch global state, they move into a `Module.Serial` module at the end of the
same file, which imports the async module's public helpers and reuses its setup
through `setup {Module, :scope}`, so the rest of the file stays concurrent.
Socket suites whose player ticks only the test drives use `Valimc.TestPlayer`
(`test/support/client.ex`) for the private world, login, clock parking and ticks.

Rust code lives in `native/` (`valimc_core` pure crate, `valimc_nif` Rustler shim,
built by the native compiler in `mix.exs` and loaded by `Valimc.Native`).
Run `cargo fmt --check` there too.

Vanilla oracles compare Elixir output with the pinned Mojang jar. Run the stages
a change affects, named stages, or every stage in parallel (logs under
`.local/vanilla-checks/`):

```sh
python3 scripts/check_vanilla.py --changed
python3 scripts/check_vanilla.py --changed --list
python3 scripts/check_vanilla.py --only player_fit,player_pose
python3 scripts/check_vanilla.py --only 'worldgen_structure_placement*' --only tcp
python3 scripts/check_vanilla.py --audit
```

`--changed [REV]` runs the stages that the changes since REV (default: the merge
base with `origin/main`), committed or not, can affect, and prints why each was
chosen; with `--list` it only prints them. It follows each stage's scripts, oracle
sources and declared inputs, the facts it compares, and the global inputs (build
files, what runs a step, the pin), which select everything. For ValiMC's code it uses what
the stage's checks ran: every passing stage records the functions (NIFs included)
its checks executed and the git tree it ran on, in the main checkout's
`.local/oracle-cache/coverage/`. A change to `lib/` or `priv/` selects the stage when
it touches one of those functions, the module that holds them outside a function, a
module they need at compile time, or a `priv/` file such a module reads, unless the
module compiles to the same code as then (`scripts/elixir_code.py`). A change to
`native/` selects it when a native function it ran compiles to different code: the
checks run on a NIF build that counts its functions, and `scripts/native_code.py`
digests what rustc emits for each before optimisation, with the constants, tables,
layouts and inlined helpers it uses. So a comment, a moved line or a derive nothing
uses selects no stage, and a changed constant selects every stage that ran a function
using it. When nothing a stage ran changed since its record, it is not selected.
Without a record, or when its scripts, oracles or inputs changed since, or when only
changes older than REV touched what it ran, the stage falls back to a static
clause-level call graph (from the build's debug info, following message tags into
callbacks), which reaches much more: checks that start region owners reach most of
the server. `tcp` always uses the static graph.
`--only` takes exact stage names, comma-separated or repeated;
only a name with `*`, `?` or `[` is a glob, a name that matches no stage is an error,
and merged stages keep their old names as aliases. `tcp` is the official-codec
session against plain and encrypted servers.

Vanilla's side of a stage is cached by content in the main checkout's
`.local/oracle-cache/`, shared by every worktree: an oracle run's key covers the
pinned jar and libraries, the JDK and its flags, the oracle's source and every
source it names, its arguments and environment variables, the repo files it
declares (`INPUTS` in `vanilla_stages.py`) and the earlier oracle outputs it reads.
Oracles run in a directory holding only their declared inputs, so an undeclared
read fails, and `--audit` fails on a repo path an oracle names but does not
declare. Steps that read ValiMC's output, and every check, always run. Identical
oracle runs within one run happen once. `--no-cache` reruns every oracle;
`VALIMC_ORACLE_CACHE_GB` (default 8) bounds the cache. Classes compile once per
source tree into `.local/oracle-cache/classes/`.

Fact extraction that only feeds comparisons with committed facts (`regen` steps:
the pin, registries, worldgen facts, survival and shape tables, command trees) runs
from the cache; when its key is not cached (a version bump, an extractor change),
the run reports it as not verified, and `--regen` runs it. Check
scripts are compiled into a module before they run: evaluated code is interpreted
and takes up to forty times as long. Small warm stages run in groups whose checks
share one BEAM and whose verify steps share one JVM (`VerifyBatch.java`); one that
fails there reruns alone, and that result counts (`--no-batch` gives each its own). Stages start longest
first from earlier runs' durations (`.local/oracle-cache/timings.json`); the
all-core oracles run one at a time, sized to the cores the other jobs leave. A run
of more than six stages takes a heavy-job slot itself; smaller runs take none.

Register every new `scripts/*Oracle.java` or `scripts/check_*.exs` in
`scripts/vanilla_stages.py` and declare the repo files an oracle reads; `--audit`
fails otherwise. The runner compiles into a private build directory, so editing
code during a run cannot change its result. A worktree without its own
`research/vanilla-bundle`, server jar or JDK uses the main checkout's.

A feature that comes, or a gap that is found, is noted in the
[checklist](tickets/done/VMC-030.md) (`scripts/checklist.json`): every behaviour
and registry entry of vanilla has a status there, and the stage `checklist` fails
without one. `python3 scripts/checklist_methods.py --add STAGE` notes which of
Mojang's methods a new stage runs.

At a milestone boundary, run the broad gate in the background and fix failures:

```sh
mix format --check-formatted
python3 scripts/heavy.py python3 scripts/run_tests.py
python3 scripts/check_vanilla.py
MIX_ENV=prod python3 scripts/heavy.py mix release --overwrite
```

Never overwrite a release under client test; use a separate `MIX_BUILD_PATH`.

## Client validation

A dedicated tester plays a milestone's scenarios with the real client: see
[client testing](client-testing.md). How the client takes its input is in
[its own page](mouse-testing.md).

Keep graphical test worlds at noon: pause `minecraft:overworld`, set its ticks to
6000 through `Valimc.World.Clock.configure/1`, then `flush/0`. Test worlds are
disposable; preserve journal/receipt consistency within a dataset and reset the
whole dataset rather than one side of a committed transfer.

## Git

Commit directly to `main`. Before every commit or push:

```sh
python3 scripts/audit_public_tree.py
git diff --check
git diff --cached
```

The audit also runs `scripts/lint_docs.py` (ticket status and folder, roadmap length,
readable prose, links) and `scripts/check_layers.py`, which fails on a
dependency on a higher-ranked context (see
[architecture](architecture.md#contexts-and-layering)); `--report` prints the
edges between contexts and the largest dependency cycle. Stage explicit paths. Push validated work with normal
pushes; never force-push without permission. Report actual push outcomes.

## A new Minecraft version

1. Compare Mojang's reports of both jars first (`net.minecraft.data.Main --reports --server`):
   packets, registries and data files say how large it is and give the tickets.
2. Change `priv/version.json` and `research/mojang-version.json`, run `prepare_vanilla.py`, decompile
   privately, and write the fact files anew with `scripts/regenerate_facts.py STAGE…`; a class by
   class comparison of both sources gives the rules that changed. A file still stamped with the old
   version stops the build.
3. Repair the oracles until they compile, then stage by stage until all pass, at last with
   `--regen`. New blocks, entities and
   screens get tickets of their own.
4. Add the new data fixes to `Storage.DataFix`, with cases in `DataFixOracle`, and rehearse a world
   with `scripts/rehearse_upgrade.py`.

## Private vanilla inspection

The release pin is `priv/version.json` (name, data version, protocol, jar SHA-1),
read by `Valimc.Data.Version` and `scripts/pinned.py`; `research/mojang-version.json`
must name the same release. `prepare_vanilla.py` verifies/extracts the pinned jar; `java_tool.py NAME ARGS`
runs one oracle (all sources compile together, only when changed). Use `javap -c -p`
first. Keep decompiler tools, dumps and raw outputs under ignored `research/` or
`.local/`; record jar/tool hashes and classes/methods in the ticket. Publish no
Mojang code, assets or jars.

## Measurement

Benchmark performance changes with matched workloads. Preserve raw data, revision,
hardware/schedulers, tick time, latency, failures and memory. See
[measurements](performance.md). Optimize measured bottlenecks.
