import Config

case System.get_env("VALIMC_GAME_MODE") do
  nil -> :ok
  "survival" -> config :valimc, default_game_mode: :survival
  "creative" -> config :valimc, default_game_mode: :creative
  "adventure" -> config :valimc, default_game_mode: :adventure
  "spectator" -> config :valimc, default_game_mode: :spectator
  _ -> raise "VALIMC_GAME_MODE must be survival, creative, adventure or spectator"
end

case System.get_env("VALIMC_ONLINE_MODE") do
  nil -> :ok
  "true" -> config :valimc, online_mode: true
  "false" -> config :valimc, online_mode: false
  _ -> raise "VALIMC_ONLINE_MODE must be true or false"
end

case System.get_env("VALIMC_ENCRYPTION") do
  nil -> :ok
  "true" -> config :valimc, encrypt_login: true
  "false" -> config :valimc, encrypt_login: false
  _ -> raise "VALIMC_ENCRYPTION must be true or false"
end

case System.get_env("VALIMC_OPERATORS") do
  nil ->
    :ok

  "*" ->
    config :valimc, operators: :all

  names ->
    config :valimc, operators: names |> String.split(",", trim: true) |> Enum.map(&String.trim/1)
end

for {variable, key} <- [
      {"VALIMC_WHITE_LIST", :white_list},
      {"VALIMC_ENFORCE_WHITELIST", :enforce_whitelist},
      {"VALIMC_ACCEPTS_TRANSFERS", :accepts_transfers},
      {"VALIMC_CONSOLE", :console},
      {"VALIMC_RCON", :rcon},
      {"VALIMC_BROADCAST_RCON_TO_OPS", :broadcast_rcon_to_ops}
    ] do
  case System.get_env(variable) do
    nil -> :ok
    "true" -> config :valimc, [{key, true}]
    "false" -> config :valimc, [{key, false}]
    _ -> raise "#{variable} must be true or false"
  end
end

if port = System.get_env("VALIMC_RCON_PORT") do
  config :valimc, rcon_port: String.to_integer(port)
end

if password = System.get_env("VALIMC_RCON_PASSWORD") do
  config :valimc, rcon_password: password
end

if minutes = System.get_env("VALIMC_PLAYER_IDLE_TIMEOUT") do
  config :valimc, player_idle_timeout: String.to_integer(minutes)
end

if port = System.get_env("VALIMC_PORT") do
  config :valimc, port: String.to_integer(port)
end

if ip = System.get_env("VALIMC_BIND") do
  {:ok, address} = :inet.parse_address(String.to_charlist(ip))
  config :valimc, ip: address
end

if ip = System.get_env("VALIMC_PROFILER_BIND") do
  case :inet.parse_address(String.to_charlist(ip)) do
    {:ok, address} -> config :valimc, profiler_ip: address
    _ -> raise "VALIMC_PROFILER_BIND must be an IPv4 or IPv6 address"
  end
end

if port = System.get_env("VALIMC_PROFILER_PORT") do
  case Integer.parse(port) do
    {value, ""} when value in 0..65_535 -> config :valimc, profiler_port: value
    _ -> raise "VALIMC_PROFILER_PORT must be an integer in 0..65535"
  end
end

if url = System.get_env("VALIMC_PROFILER_URL") do
  uri =
    case URI.new(url) do
      {:ok, uri} -> uri
      _ -> raise "VALIMC_PROFILER_URL must be an absolute HTTP(S) origin without a path"
    end

  unless uri.scheme in ["http", "https"] and is_binary(uri.host) and uri.host != "" and
           not String.contains?(uri.host, "*") and
           uri.port in 1..65_535 and is_nil(uri.userinfo) and is_nil(uri.query) and
           is_nil(uri.fragment) and uri.path in [nil, "", "/"] do
    raise "VALIMC_PROFILER_URL must be an absolute HTTP(S) origin without a path"
  end

  origin = URI.to_string(%{uri | path: nil})
  config :valimc, profiler_url: origin

  config :valimc, Valimc.Net.Profiler.Endpoint,
    url: [scheme: uri.scheme, host: uri.host, port: uri.port],
    check_origin: [origin]
end

if path = System.get_env("VALIMC_PROFILER_PATH") do
  config :valimc, profiler_path: path
end

if path = System.get_env("VALIMC_BACKUPS") do
  config :valimc, backup_path: path
end

for {variable, key, range} <- [
      {"VALIMC_BACKUP_HOURS", :backup_hours, 0..8760},
      {"VALIMC_BACKUP_KEEP", :backup_keep, 1..10_000}
    ],
    text = System.get_env(variable) do
  case Integer.parse(text) do
    {value, ""} when value >= range.first and value <= range.last ->
      config :valimc, [{key, value}]

    _ ->
      raise "#{variable} must be an integer in #{range.first}..#{range.last}"
  end
end

if path = System.get_env("VALIMC_WORLD") do
  config :valimc, world_path: path
end

case System.get_env("VALIMC_GENERATOR") do
  nil -> :ok
  "flat" -> config :valimc, generator: :flat
  "vanilla" -> config :valimc, generator: :vanilla
  _ -> raise "VALIMC_GENERATOR must be flat or vanilla"
end

if level_type = System.get_env("VALIMC_LEVEL_TYPE") do
  config :valimc, level_type: level_type
end

if generator_settings = System.get_env("VALIMC_GENERATOR_SETTINGS") do
  config :valimc, generator_settings: generator_settings
end

case System.get_env("VALIMC_GENERATE_STRUCTURES") do
  nil -> :ok
  "true" -> config :valimc, generate_structures: true
  "false" -> config :valimc, generate_structures: false
  _ -> raise "VALIMC_GENERATE_STRUCTURES must be true or false"
end

if seed = System.get_env("VALIMC_SEED") do
  case Integer.parse(seed) do
    {value, ""} when value >= -9_223_372_036_854_775_808 and value <= 9_223_372_036_854_775_807 ->
      config :valimc, seed: value

    _ ->
      raise "VALIMC_SEED must be a 64-bit integer"
  end
end

for {variable, key} <- [
      {"VALIMC_VIEW_DISTANCE", :view_distance},
      {"VALIMC_SIMULATION_DISTANCE", :simulation_distance}
    ],
    distance = System.get_env(variable) do
  case Integer.parse(distance) do
    {value, ""} when value in 2..32 -> config :valimc, [{key, value}]
    _ -> raise "#{variable} must be an integer in 2..32"
  end
end

if cells = System.get_env("VALIMC_WORLDGEN_PROTO_CELLS") do
  case Integer.parse(cells) do
    {value, ""} when value > 0 -> config :valimc, worldgen_proto_cells: value
    _ -> raise "VALIMC_WORLDGEN_PROTO_CELLS must be a positive integer"
  end
end

if threads = System.get_env("VALIMC_WORLDGEN_THREADS") do
  case Integer.parse(threads) do
    {value, ""} when value > 0 -> config :valimc, worldgen_threads: value
    _ -> raise "VALIMC_WORLDGEN_THREADS must be a positive integer"
  end
end

if text = System.get_env("VALIMC_MAX_LOGINS_PER_ADDRESS") do
  case Integer.parse(text) do
    {value, ""} when value >= 0 -> config :valimc, max_logins_per_address: value
    _ -> raise "VALIMC_MAX_LOGINS_PER_ADDRESS must be 0 or a positive integer"
  end
end

# Game rules' values for a world that never set them (VMC-006d).
game_rules =
  for {variable, rule, max} <- [
        {"VALIMC_RESPAWN_RADIUS", :respawn_radius, 2_147_483_647},
        {"VALIMC_RANDOM_TICK_SPEED", :random_tick_speed, 4096}
      ],
      text = System.get_env(variable),
      into: %{} do
    case Integer.parse(text) do
      {value, ""} when value >= 0 and value <= max -> {rule, value}
      _ -> raise "#{variable} must be an integer in 0..#{max}"
    end
  end

if game_rules != %{}, do: config(:valimc, game_rules: game_rules)
