defmodule Valimc.World.GameRules do
  @moduledoc """
  Game rules (VMC-053, VMC-085, VMC-006d): every rule of vanilla's registry, its
  type, default and bounds from the generated command facts
  (`CommandTreeOracle facts`), read by gameplay and command feedback without
  depending on the command layer.

  The environment owner (`Valimc.World.Clock`) holds the three rules it runs
  (`clock/0`); every other rule `/gamerule` or the client's game rule screen
  changed is kept in the world's settings (`Valimc.World.Settings`'s
  `game_rules`), published in `:persistent_term` after a durable write. A
  rule never changed has the server's configured value (`:game_rules`, such
  as `VALIMC_RESPAWN_RADIUS`), else vanilla's default.

  A change runs vanilla's `MinecraftServer.onGameRuleChanged`: the rules the
  client reads (`reduced_debug_info`, `immediate_respawn`, `limited_crafting`)
  reach every online player.
  """
  use Valimc.Data.Facts, "commands/facts.json"

  alias Valimc.Player.PlayerList
  alias Valimc.Protocol.Packets

  @int_max 2_147_483_647

  # Rule => %{type, default, min, max}, in the registry's order.
  @rules Map.new(@facts["game_rules"], fn row ->
           type = %{"bool" => :bool, "int" => :int}[row["type"]]

           default =
             case type do
               :bool -> row["default"] == "true"
               :int -> String.to_integer(row["default"])
             end

           {String.to_atom(row["id"]),
            %{type: type, default: default, min: row["min"], max: row["max"] || @int_max}}
         end)

  @names @facts["game_rules"] |> Enum.map(&String.to_atom(&1["id"])) |> Enum.sort()

  # Rule => the environment owner's configure operation.
  @clock %{
    advance_time: :advance_time,
    advance_weather: :advance_weather,
    natural_health_regeneration: :natural_regeneration
  }

  @doc """
  A rule's value: a test's override in `:persistent_term`, else the world's
  stored value, else the configured one, else vanilla's default. The clock's rules come from the
  environment owner (a call: not for hot paths, never from the clock itself).
  """
  def get(rule) do
    case :persistent_term.get({__MODULE__, rule}, nil) do
      nil when is_map_key(@clock, rule) ->
        clock_value(rule, Valimc.World.Clock.snapshot())

      nil ->
        stored(Valimc.World.Settings.get(:game_rules), rule)

      value ->
        value
    end
  end

  @doc "The value of `rule` with the world's `stored` ones: its own, else the server's configured one, else vanilla's default."
  def stored(stored, rule) do
    case stored do
      %{^rule => value} -> value
      _ -> Map.get(Valimc.config(:game_rules), rule, Map.fetch!(@rules, rule).default)
    end
  end

  defp clock_value(:advance_time, snapshot), do: snapshot.advance_time
  defp clock_value(:advance_weather, snapshot), do: snapshot.weather.advance_weather
  defp clock_value(:natural_health_regeneration, snapshot), do: snapshot.natural_regeneration

  @doc "Every rule, by name, sorted."
  def names, do: @names

  @doc "A rule by its name (`keep_inventory` or `minecraft:keep_inventory`), or nil."
  def find(name) when is_binary(name) do
    id = String.replace_prefix(name, "minecraft:", "")
    Enum.find(@names, &(Atom.to_string(&1) == id))
  end

  @doc "A rule's vanilla default (nil for an unknown rule)."
  def default(rule), do: if(spec = @rules[rule], do: spec.default)

  @doc "A rule's type (`:bool` or `:int`) and bounds."
  def spec(rule), do: Map.fetch!(@rules, rule)

  @doc "The rules the environment owner holds, each with its configure operation."
  def clock, do: @clock

  @doc "Whether `value` is one `rule` takes: its type, and an integer within its bounds."
  def valid?(rule, value) do
    case @rules[rule] do
      %{type: :bool} -> is_boolean(value)
      %{type: :int, min: min, max: max} -> is_integer(value) and value >= min and value <= max
      nil -> false
    end
  end

  @doc """
  Vanilla's `GameRule.deserialize`: the rule's argument parses the whole
  text (`true` or `false`; a 32-bit integer within its bounds).
  """
  def parse(rule, text) when is_binary(text) do
    value =
      case {@rules[rule], text} do
        {%{type: :bool}, "true"} ->
          true

        {%{type: :bool}, "false"} ->
          false

        {%{type: :int}, text} ->
          if text =~ ~r/\A-?[0-9]{1,10}\z/, do: String.to_integer(text)

        _ ->
          nil
      end

    if value != nil and valid?(rule, value), do: {:ok, value}, else: :error
  end

  @doc "A value as vanilla serializes it (`Boolean.toString`, `Integer.toString`)."
  def serialize(value), do: to_string(value)

  @doc "Vanilla's command result: 1 or 0 for a boolean rule, the value for an integer rule."
  def command_result(true), do: 1
  def command_result(false), do: 0
  def command_result(value) when is_integer(value), do: value

  @doc "Every rule's value as the client's game rule screen reads them (`game_rule_values`)."
  def values do
    snapshot = Valimc.World.Clock.snapshot()
    stored = Valimc.World.Settings.get(:game_rules)

    for rule <- @names do
      value =
        cond do
          is_map_key(@clock, rule) -> clock_value(rule, snapshot)
          true -> stored(stored, rule)
        end

      {rule, :persistent_term.get({__MODULE__, rule}, value)}
    end
  end

  @doc """
  Set `rule` to `value` durably: `:ok` (and the change reaches the clients
  that read it), `:unchanged`, or `{:error, reason}` when nothing changed.
  """
  def set(rule, value) do
    true = valid?(rule, value)

    result =
      case @clock do
        %{^rule => operation} -> Valimc.World.Clock.configure({operation, value})
        _ -> Valimc.World.Settings.put_rule(rule, value)
      end

    if result == :ok, do: changed(rule, value)
    result
  end

  # `MinecraftServer.onGameRuleChanged`: the rules the client reads. The
  # others take effect where they are read; the clock republishes its own.
  defp changed(:reduced_debug_info, value),
    do: PlayerList.broadcast({:own_entity_event, if(value, do: 22, else: 23)})

  defp changed(:immediate_respawn, value),
    do: PlayerList.broadcast({:packet, game_event(11, value)})

  defp changed(:limited_crafting, value),
    do: PlayerList.broadcast({:limited_crafting, game_event(12, value)})

  defp changed(_rule, _value), do: :ok

  defp game_event(type, value),
    do: Packets.packet("game_event", <<type, if(value, do: 1.0, else: 0.0)::float-32>>)
end
