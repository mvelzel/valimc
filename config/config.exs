import Config

config :valimc,
  ip: {127, 0, 0, 1},
  port: 25565,
  acceptors: 8,
  max_connections: 2048,
  max_players: 512,
  # Connections one public address may have open before play; 0 is no limit.
  max_logins_per_address: 32,
  max_regions: 1024,
  # Factor on owner call budgets and request deadlines (VMC-073); tests on a loaded
  # host raise it.
  owner_call_scale: 1,
  # server.properties `view-distance` (2..32): clients track the distance they
  # request, at least 2 and at most this (VMC-070). `simulation-distance`: chunks
  # within it of a player (and within view-distance) load and tick, whatever the
  # client renders (VMC-077e1).
  view_distance: 10,
  simulation_distance: 10,
  # A region without tickets and work in flight saves and unloads after this long.
  region_unload_delay_ms: 10_000,
  # How long the sections of one group's tick save and unload; at least one does.
  region_unload_ms: 20,
  # A group cuts its sections' changes into one log record this often (VMC-077f/j).
  region_commit_ms: 500,
  # Proto chunks a dimension's generation keeps in memory (VMC-077q, about
  # 200 KB each in the overworld); past it, untouched terrain is dropped and
  # other proto chunks spill to a scratch file.
  worldgen_proto_cells: 1024,
  # Background generation threads (VMC-081c); nil is one per core.
  worldgen_threads: nil,
  # Sections whose loaded chunks come near share a group process (VMC-077j2).
  regionizer: true,
  item_simulation: true,
  cooking_simulation: true,
  # What runs a command block minecart's command (`World.Section.CommandCarts`).
  block_commands: Valimc.Commands.CommandBlocks,
  world_path: "world",
  # Backups of the running world (VMC-055a): their folder (nil: `backups` beside
  # the world's), how many stay, and the hours between them (0: only `/backup`).
  backup_path: nil,
  backup_keep: 10,
  backup_hours: 0,
  # Terrain of new worlds (VMC-024d): :flat or :vanilla (overworld noise terrain
  # for `seed`, random when nil). Existing worlds keep the generator in their
  # world.json.
  generator: :flat,
  seed: nil,
  # A new vanilla world's generation settings (VMC-028a), as `server.properties`
  # gives them: `level-type` (a world preset), `generator-settings` (flat
  # settings JSON) and `generate-structures`.
  level_type: "minecraft:normal",
  # Whether a new world is hardcore (VMC-010i); it stays what it was made.
  hardcore: false,
  generator_settings: nil,
  generate_structures: true,
  motd: "ValiMC · Elixir/OTP development server",
  max_packet_bytes: 2_097_152,
  # What may wait for a connection at two looks in a row (`Player.Backlog`).
  max_mailbox: 4096,
  # Overloaded connections stop gracefully; a stuck one is killed after this delay.
  overload_kill_ms: 5_000,
  # The minimum heap in words of a region group hosting eight players or more (VMC-081b:
  # 64 MB makes its collections rare), less for fewer; nil keeps the VM's default.
  region_min_heap_words: 8_000_000,
  # Region tick behaviours (VMC-066) and whether owners tick on a timer or by `Region.step/2`.
  tick_behaviours: [],
  region_ticks: :timer,
  # Whether player clocks tick on a timer or only on explicit ticks (tests, VMC-073).
  player_ticks: :timer,
  # A fixed random tick speed for a test scope; nil reads the `random_tick_speed`
  # game rule.
  random_tick_speed: nil,
  # Game rules' values for a world that never set them, before vanilla's
  # defaults (VMC-006d): a rule the world stores wins.
  game_rules: %{},
  # macOS `fsync` stops at the drive cache; flush through it (F_FULLFSYNC).
  full_fsync: match?({:unix, :darwin}, :os.type()),
  packets_per_second: 400,
  bytes_per_second: 4_194_304,
  compression_threshold: 256,
  encrypt_login: false,
  online_mode: false,
  # In online mode, players must sign their chat (`enforce-secure-profile`, VMC-009).
  enforce_secure_profile: true,
  default_game_mode: :creative,
  # Command operators (VMC-053): player names, or :all on a local test server.
  operators: [],
  operator_level: 4,
  # VMC-010a: the whitelist switches (vanilla's `white-list`, which vanilla
  # defaults to true, and `enforce-whitelist`) and `accepts-transfers`.
  white_list: false,
  enforce_whitelist: false,
  accepts_transfers: false,
  # The settings of `server.properties` (VMC-010h, `Valimc.Admin.Properties`): the
  # server list, the query protocol, limits on what a client sends, the log.
  # Their file's folder, which may hold a `server-icon.png`.
  server_folder: ".",
  enable_status: true,
  enable_legacy_status: true,
  # Whom to turn to, for a client that reports the server; and the ids of which a client
  # must name one in its address (`host?_id=...`), separated by commas.
  status_contact: "",
  allowed_connection_ids: "",
  hide_online_players: false,
  query: false,
  query_port: 25_565,
  chat_spam_seconds: 10,
  command_spam_seconds: 10,
  rate_limit: 0,
  prevent_proxy_connections: false,
  # And what they say of the world and its players (VMC-010h2). A nil `difficulty` is
  # the world's own; `given_settings` are those the file or a variable gave, which
  # win over what the world has saved.
  given_settings: [],
  allow_flight: false,
  difficulty: nil,
  entity_range_percentage: 100,
  force_game_mode: false,
  function_level: 2,
  initial_enabled_packs: ["vanilla"],
  initial_disabled_packs: [],
  max_chained_updates: 1_000_000,
  max_world_size: 29_999_984,
  pause_when_empty_seconds: 60,
  spawn_protection: 16,
  log_ips: true,
  broadcast_console_to_ops: true,
  # What a client is told and asked before it plays (VMC-054a, `Valimc.Net.Welcome`).
  bug_report_link: "",
  code_of_conduct: false,
  require_resource_pack: false,
  resource_pack: "",
  resource_pack_hash: "",
  resource_pack_id: "",
  resource_pack_prompt: "",
  resource_pack_sha1: "",
  # VMC-010g: RCON, off unless enabled and given a password.
  rcon: false,
  rcon_port: 25_575,
  rcon_password: nil,
  rcon_clients: 16,
  # A client silent this long is closed (VMC-077a).
  rcon_idle_ms: 60_000,
  broadcast_rcon_to_ops: true,
  # VMC-010f: commands from standard input; off in tests.
  console: config_env() != :test,
  # VMC-010c: minutes without a player action before the idle kick; 0 is off.
  player_idle_timeout: 0,
  session_service: Valimc.Net.Auth.SessionService,
  # Who `/fetchprofile` asks, and how many it asks at once (VMC-053r5).
  profile_service: Valimc.Net.Auth.Profiles,
  profile_workers: 8,
  discovery_service: Valimc.Net.Auth.DiscoveryFetch,
  authentication_workers: 32,
  authentication_timeout_ms: 5000,
  # How long a login waits for a free authentication slot.
  admission_call_ms: 1000,
  max_write_batch_bytes: 4_194_304,
  login_timeout_ms: 15_000,
  keepalive_interval_ms: 10_000,
  keepalive_timeout_ms: 30_000

config :logger, :console, format: "$time $metadata[$level] $message\n"

config :phoenix, :json_library, JSON

config :valimc, Valimc.Net.Profiler.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  url: [host: "127.0.0.1"],
  pubsub_server: Valimc.ProfilePubSub,
  live_view: [signing_salt: "valimc-profile-live"],
  render_errors: [formats: [html: Valimc.Net.Profiler.Errors], layout: false],
  debug_errors: false,
  code_reloader: false,
  check_origin: ["//127.0.0.1", "//localhost"]

# Dev and test builds of the NIF (tests, oracle checks, `iex -S mix`) skip LTO and
# compile in parallel and incrementally into their own target directory, so a
# one-line Rust change rebuilds in seconds. Releases and benchmarks retain the
# full release profile, with separate outputs because only benchmarks use parity.
fast = config_env() in [:dev, :test]

# `scripts/check_vanilla.py` runs its checks on an instrumented build, which tells
# the native functions each stage ran (`scripts/native_code.py`).
coverage = fast and System.get_env("VALIMC_NATIVE_COVERAGE") == "1"

target =
  cond do
    coverage -> "cover"
    fast -> "fast"
    true -> Atom.to_string(config_env())
  end

native_env =
  if fast do
    [
      {"CARGO_PROFILE_RELEASE_LTO", "false"},
      {"CARGO_PROFILE_RELEASE_CODEGEN_UNITS", "16"},
      {"CARGO_PROFILE_RELEASE_INCREMENTAL", "true"}
    ]
  else
    []
  end

native_env =
  if coverage do
    flags = "-Cinstrument-coverage -Csymbol-mangling-version=v0 --cfg valimc_coverage"

    # `coverage(off)` on the hottest kernels, whose atomic counters every core would
    # share, is still an unstable attribute.
    [
      {"RUSTFLAGS", flags},
      {"RUSTC_BOOTSTRAP", "valimc_core"},
      {"LLVM_PROFILE_FILE", "/dev/null"} | native_env
    ]
  else
    native_env
  end

config :valimc, Valimc.Native,
  load_from: {:valimc, "priv/native/valimc_nif-#{config_env()}"},
  env: [{"CARGO_TARGET_DIR", Path.expand("../native/target/#{target}", __DIR__)} | native_env]

# Oracle and benchmark NIFs (the crate's `parity` feature) are left out of releases.
if config_env() != :prod do
  config :valimc, Valimc.Native, features: ["parity"]
end

import_config "#{config_env()}.exs"
