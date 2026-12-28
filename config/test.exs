import Config

config :valimc,
  item_simulation: false,
  cooking_simulation: false,
  port: 0,
  world_path: nil,
  acceptors: 2,
  view_distance: 2,
  # Owners stay loaded unless a test scope lowers this (VMC-077e).
  region_unload_delay_ms: 600_000,
  # Tests that wait for a commit wait less.
  region_commit_ms: 50,
  # A loaded host (parallel suites, other work) can take seconds to answer (VMC-073).
  owner_call_scale: 20,
  # Fixtures expect fresh players at the spawn block.
  game_rules: %{respawn_radius: 0},
  full_fsync: false,
  overload_kill_ms: 200,
  max_mailbox: 256,
  operators: :all,
  # Nor do worlds without players stop.
  pause_when_empty_seconds: 0,
  # Many concurrent test groups host players; the VM default heap suffices.
  region_min_heap_words: nil

# A test client answers keepalives only while it reads packets, not while its test waits
# for something else, which a loaded host makes slow.
config :valimc, keepalive_timeout_ms: 240_000

config :logger, level: :warning
config :stream_data, max_runs: String.to_integer(System.get_env("STREAM_RUNS", "100"))

# `mix test --failed` reads one file; the partitions of `scripts/run_tests.py` each keep their own.
if manifest = System.get_env("VALIMC_TEST_FAILURES"),
  do: config(:ex_unit, failures_manifest_path: manifest)
