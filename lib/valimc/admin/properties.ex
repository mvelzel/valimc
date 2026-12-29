defmodule Valimc.Admin.Properties do
  @moduledoc """
  The server's settings (VMC-010h): vanilla's `server.properties`, read once at the
  start from `VALIMC_PROPERTIES`, else from the folder the server runs in when it is
  there. Each setting also has a variable of the environment, which wins:
  `spawn-protection` is `VALIMC_SPAWN_PROTECTION`. What neither gives keeps the value of the
  configuration. The file is never written.

  A value vanilla cannot read in the file counts as not given, as in vanilla; one in a
  variable stops the start.
  """
  require Logger

  @modes ~w(survival creative adventure spectator)a
  @difficulties ~w(peaceful easy normal hard)a

  # {property, what `Valimc.config/1` calls it, its type}, and the variable where that
  # is not made from the property's name.
  @settings [
    {"accepts-transfers", :accepts_transfers, :boolean},
    {"allow-flight", :allow_flight, :boolean},
    {"allowed-connection-ids", :allowed_connection_ids, :text},
    {"broadcast-console-to-ops", :broadcast_console_to_ops, :boolean},
    {"broadcast-rcon-to-ops", :broadcast_rcon_to_ops, :boolean},
    {"bug-report-link", :bug_report_link, :text},
    {"chat-spam-threshold-seconds", :chat_spam_seconds, :integer},
    {"command-spam-threshold-seconds", :command_spam_seconds, :integer},
    {"difficulty", :difficulty, {:one_of, @difficulties}},
    {"enable-code-of-conduct", :code_of_conduct, :boolean},
    {"enable-legacy-status", :enable_legacy_status, :boolean},
    {"enable-query", :query, :boolean, "VALIMC_QUERY"},
    {"enable-rcon", :rcon, :boolean, "VALIMC_RCON"},
    {"enable-status", :enable_status, :boolean},
    {"enforce-secure-profile", :enforce_secure_profile, :boolean},
    {"enforce-whitelist", :enforce_whitelist, :boolean},
    {"entity-broadcast-range-percentage", :entity_range_percentage, {:clamp, 10, 1000}},
    {"force-gamemode", :force_game_mode, :boolean},
    {"function-permission-level", :function_level, {:clamp, 0, 4}},
    {"gamemode", :default_game_mode, {:one_of, @modes}, "VALIMC_GAME_MODE"},
    {"generate-structures", :generate_structures, :boolean},
    {"generator-settings", :generator_settings, :json},
    {"hardcore", :hardcore, :boolean},
    {"hide-online-players", :hide_online_players, :boolean},
    {"initial-disabled-packs", :initial_disabled_packs, :names},
    {"initial-enabled-packs", :initial_enabled_packs, :names},
    {"level-name", :world_path, :text, "VALIMC_WORLD"},
    {"level-seed", :seed, :seed, "VALIMC_SEED"},
    {"level-type", :level_type, :lower},
    {"log-ips", :log_ips, :boolean},
    {"max-chained-neighbor-updates", :max_chained_updates, :integer},
    {"max-players", :max_players, {:clamp, 0, 100_000}},
    {"max-world-size", :max_world_size, {:clamp, 1, 29_999_984}},
    {"motd", :motd, :text},
    {"network-compression-threshold", :compression_threshold, :threshold},
    {"online-mode", :online_mode, :boolean},
    {"op-permission-level", :operator_level, {:clamp, 0, 4}},
    {"pause-when-empty-seconds", :pause_when_empty_seconds, :integer},
    {"player-idle-timeout", :player_idle_timeout, :integer},
    {"prevent-proxy-connections", :prevent_proxy_connections, :boolean},
    {"query.port", :query_port, :integer},
    {"rate-limit", :rate_limit, :integer},
    {"rcon.password", :rcon_password, :text},
    {"rcon.port", :rcon_port, :integer},
    {"require-resource-pack", :require_resource_pack, :boolean},
    {"resource-pack", :resource_pack, :text},
    {"resource-pack-hash", :resource_pack_hash, :text},
    {"resource-pack-id", :resource_pack_id, :text},
    {"resource-pack-prompt", :resource_pack_prompt, :text},
    {"resource-pack-sha1", :resource_pack_sha1, :text},
    {"server-ip", :ip, :address, "VALIMC_BIND"},
    {"server-port", :port, :integer, "VALIMC_PORT"},
    {"simulation-distance", :simulation_distance, {:clamp, 2, 32}},
    {"spawn-protection", :spawn_protection, :integer},
    {"status-contact-details", :status_contact, :text},
    {"view-distance", :view_distance, {:clamp, 2, 32}},
    {"white-list", :white_list, :boolean}
  ]

  # Without effect here, and what vanilla does without them. Named in the log when a
  # file asks for more.
  @without %{
    "enable-jmx-monitoring" => "false",
    # Every login has a key of its own.
    "key-rotation-period-seconds" => "60",
    "management-server-enabled" => "false",
    "text-filtering-config" => ""
  }

  @doc "Every setting: `{property, config key, type, variable}`."
  def settings do
    for setting <- @settings do
      case setting do
        {property, key, type} -> {property, key, type, variable(property)}
        full -> full
      end
    end
  end

  defp variable(property),
    do: "VALIMC_" <> (property |> String.upcase() |> String.replace(["-", "."], "_"))

  @doc "Read the settings into the application's configuration, before anything starts."
  def load!(environment \\ System.get_env()) do
    {path, file} = file!(environment)

    given =
      for {property, key, _type, variable} <- settings(),
          environment[variable] != nil or file[property] != nil,
          do: key

    put(:given_settings, given)

    for {property, key, type, variable} <- settings() do
      case {environment[variable], file[property]} do
        {nil, nil} ->
          :ok

        {nil, text} ->
          case value(type, text) do
            {:ok, value} -> put(key, value)
            :error -> Logger.warning("#{property} in #{path} does not take #{inspect(text)}")
          end

        {text, _} ->
          with false <- type == :boolean and String.downcase(text) not in ["true", "false"],
               {:ok, value} <- value(type, text),
               do: put(key, value),
               else: (_ -> raise("#{variable} does not take #{inspect(text)}"))
      end
    end

    if path, do: put(:server_folder, Path.dirname(path))

    # A server that comes with vanilla's settings generates vanilla's worlds.
    if path != nil and environment["VALIMC_GENERATOR"] == nil,
      do: Application.put_env(:valimc, :generator, :vanilla)

    for {property, nothing} <- @without,
        Map.get(file, property, nothing) != nothing,
        do: Logger.warning("#{property} in #{path} has no effect on ValiMC")

    :ok
  end

  defp put(key, value), do: Application.put_env(:valimc, key, value)

  defp file!(environment) do
    named = environment["VALIMC_PROPERTIES"]
    path = named || "server.properties"

    case File.read(path) do
      {:ok, bytes} -> {path, parse(bytes)}
      {:error, :enoent} when named == nil -> {nil, %{}}
      {:error, reason} -> raise "#{path} cannot be read: #{:file.format_error(reason)}"
    end
  end

  @doc "`text` as a setting of `type` has it, `{:ok, value}`, or `:error` for what does not read."
  def value(:text, text), do: {:ok, text}
  def value(:lower, text), do: {:ok, String.downcase(text)}
  def value(:json, text), do: {:ok, if(text == "", do: "{}", else: text)}

  def value(:names, text),
    do:
      {:ok, for(name <- String.split(text, ","), name = String.trim(name), name != "", do: name)}

  def value(:boolean, text), do: {:ok, String.downcase(text) == "true"}

  def value(:integer, text) do
    # `Integer.parseInt`.
    if text =~ ~r/\A[+-]?[0-9]+\z/ do
      number = String.to_integer(text)
      if number in -2_147_483_648..2_147_483_647, do: {:ok, number}, else: :error
    else
      :error
    end
  end

  def value({:clamp, low, high}, text),
    do: with({:ok, number} <- value(:integer, text), do: {:ok, number |> max(low) |> min(high)})

  # No compression at all below 0.
  def value(:threshold, text),
    do: with({:ok, number} <- value(:integer, text), do: {:ok, if(number >= 0, do: number)})

  def value({:one_of, names}, text) do
    case value(:integer, text) do
      # A number names one of them; the first for one there is not, but for
      # difficulties, which start over.
      {:ok, number} when names == @difficulties -> {:ok, Enum.at(names, Integer.mod(number, 4))}
      {:ok, number} -> {:ok, if(number in 0..3, do: Enum.at(names, number), else: hd(names))}
      :error -> named(names, text)
    end
  end

  # `WorldOptions.parseSeed`: a number, else the text's hash; nothing for a random one.
  def value(:seed, text) do
    trimmed = String.trim(text)

    cond do
      trimmed == "" ->
        {:ok, nil}

      trimmed =~ ~r/\A[+-]?[0-9]+\z/ and
          String.to_integer(trimmed) in -0x8000000000000000..0x7FFFFFFFFFFFFFFF ->
        {:ok, String.to_integer(trimmed)}

      true ->
        {:ok, hash(trimmed)}
    end
  end

  def value(:address, ""), do: {:ok, {0, 0, 0, 0}}

  def value(:address, text) do
    with {:error, _} <- :inet.parse_address(String.to_charlist(text)),
         {:error, _} <- :inet.getaddr(String.to_charlist(text), :inet),
         do: :error
  end

  defp named(names, text) do
    case Enum.find(names, &(Atom.to_string(&1) == text)) do
      nil -> :error
      name -> {:ok, name}
    end
  end

  # `String.hashCode`.
  defp hash(text) do
    units = :unicode.characters_to_binary(text, :utf8, {:utf16, :big})

    <<hash::signed-32>> =
      <<for(<<unit::16 <- units>>, reduce: 0, do: (acc -> rem(acc * 31 + unit, 0x100000000)))::32>>

    hash
  end

  @doc "The settings a properties file holds, `%{name => text}` (Java's `Properties.load`)."
  def parse(bytes) do
    text = if String.valid?(bytes), do: bytes, else: :unicode.characters_to_binary(bytes, :latin1)

    text
    |> String.split(~r/\r\n|\n|\r/)
    |> logical([])
    |> Map.new(fn line ->
      {key, rest} = key(line, [])
      {unescape(key), unescape(rest)}
    end)
  end

  @blank [?\s, ?\t, ?\f]

  # Lines without their indent, comments and blank ones gone, and those that end in a
  # backslash joined with the next.
  defp logical([], lines), do: Enum.reverse(lines)

  defp logical([line | rest], lines) do
    case indent(line) do
      "" -> logical(rest, lines)
      <<mark, _::binary>> when mark in [?#, ?!] -> logical(rest, lines)
      line -> continued(line, rest, lines)
    end
  end

  defp continued(line, rest, lines) do
    slashes = byte_size(line) - byte_size(String.trim_trailing(line, "\\"))

    case rest do
      _ when rem(slashes, 2) == 0 ->
        logical(rest, [line | lines])

      [] ->
        logical([], [binary_part(line, 0, byte_size(line) - 1) | lines])

      [next | rest] ->
        continued(binary_part(line, 0, byte_size(line) - 1) <> indent(next), rest, lines)
    end
  end

  defp indent(<<blank, rest::binary>>) when blank in @blank, do: indent(rest)
  defp indent(line), do: line

  # The key ends at the first `=`, `:` or blank that is not escaped.
  defp key(<<?\\, char::utf8, rest::binary>>, key), do: key(rest, [key, ?\\, <<char::utf8>>])

  defp key(<<mark, rest::binary>>, key) when mark in [?=, ?:],
    do: {IO.iodata_to_binary(key), indent(rest)}

  defp key(<<blank, rest::binary>>, key) when blank in @blank do
    rest =
      case indent(rest) do
        <<mark, rest::binary>> when mark in [?=, ?:] -> indent(rest)
        rest -> rest
      end

    {IO.iodata_to_binary(key), rest}
  end

  defp key(<<char, rest::binary>>, key), do: key(rest, [key, char])
  defp key(<<>>, key), do: {IO.iodata_to_binary(key), ""}

  # By UTF-16 units: `\uD83D\uDC09` is one character.
  defp unescape(text) do
    if String.contains?(text, "\\"),
      do: :unicode.characters_to_binary(IO.iodata_to_binary(units(text)), {:utf16, :big}),
      else: text
  end

  defp units(<<?\\, ?u, hex::binary-size(4), rest::binary>>),
    do: [<<String.to_integer(hex, 16)::16>> | units(rest)]

  defp units(<<?\\, char::utf8, rest::binary>>) do
    char = Map.get(%{?t => ?\t, ?n => ?\n, ?r => ?\r, ?f => ?\f}, char, char)
    [<<char::utf16>> | units(rest)]
  end

  defp units(<<?\\>>), do: []
  defp units(<<char::utf8, rest::binary>>), do: [<<char::utf16>> | units(rest)]
  defp units(<<>>), do: []
end
