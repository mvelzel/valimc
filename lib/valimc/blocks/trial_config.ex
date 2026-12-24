defmodule Valimc.Blocks.TrialConfig do
  @moduledoc """
  How a trial spawner is set up (VMC-034u, `TrialSpawnerConfig`,
  `TrialSpawner.FullConfig`): the configurations vanilla registers, from
  TrialSpawnerOracle's facts, and those written out in a spawner's compound.

  A configuration is `%{spawn_range, total_mobs, simultaneous_mobs,
  total_added, simultaneous_added, ticks, item_ticks, potentials, tables,
  items}`: `potentials` the spawn data (fields as a spawner saves them) and
  `tables` the loot tables to eject, each `{value, weight}`; `items` the table
  of what falls in an ominous trial.
  """
  use Valimc.Data.Facts, "registry/trial_spawners.json"
  alias Valimc.Data.{Float32, NBT}
  alias Valimc.Text.{Reader, Snbt}

  @float_fields [
    {"total_mobs", :total_mobs},
    {"simultaneous_mobs", :simultaneous_mobs},
    {"total_mobs_added_per_player", :total_added},
    {"simultaneous_mobs_added_per_player", :simultaneous_added}
  ]
  @int_fields [{"spawn_range", :spawn_range}, {"ticks_between_spawn", :ticks}]

  snbt = fn text ->
    {{:compound, fields}, _} = Snbt.parse_compound(Reader.new(text))
    fields
  end

  config = fn row ->
    %{
      spawn_range: row["spawn_range"],
      total_mobs: row["total_mobs"],
      simultaneous_mobs: row["simultaneous_mobs"],
      total_added: row["total_mobs_added_per_player"],
      simultaneous_added: row["simultaneous_mobs_added_per_player"],
      ticks: row["ticks_between_spawn"],
      item_ticks: row["ticks_between_item_spawners"],
      potentials: for([data, weight] <- row["spawn_potentials"], do: {snbt.(data), weight}),
      tables: for([table, weight] <- row["loot_tables_to_eject"], do: {table, weight}),
      items: row["items_to_drop_when_ominous"]
    }
  end

  @default config.(@facts["default"])
  @configs Map.new(@facts["configs"], fn {id, row} -> {id, config.(row)} end)
  @cooldown @facts["target_cooldown_length"]
  @range @facts["required_player_range"]

  @doc "The configurations vanilla registers, by id."
  def registered, do: @configs

  @doc """
  What a spawner's compound says: `%{normal, ominous, cooldown, range}`, the
  ticks of its rest and how near a player must come.
  """
  def read(fields) do
    %{
      normal: config(fields["normal_config"]),
      ominous: config(fields["ominous_config"]),
      cooldown: integer(fields["target_cooldown_length"], @cooldown, 0),
      range: min(integer(fields["required_player_range"], @range, 1), 128)
    }
  end

  defp config({:string, id}), do: Map.get(@configs, named(id), @default)

  defp config({:compound, fields}) do
    config =
      Enum.reduce(@float_fields, @default, fn {name, key}, config ->
        case NBT.to_double(fields[name]) do
          value when is_float(value) and value >= 0 -> %{config | key => Float32.round(value)}
          _ -> config
        end
      end)

    config =
      Enum.reduce(@int_fields, config, fn {name, key}, config ->
        %{config | key => integer(fields[name], config[key], 0)}
      end)

    %{
      config
      | potentials: weighted(fields["spawn_potentials"], config.potentials, &data/1),
        tables: weighted(fields["loot_tables_to_eject"], config.tables, &id/1),
        items: id(fields["items_to_drop_when_ominous"]) || config.items
    }
  end

  defp config(_), do: @default

  defp weighted({:list, _} = list, _default, value) do
    for {:compound, %{"data" => data} = entry} <- NBT.items(list),
        value = value.(data),
        weight = integer(entry["weight"], 0, 0),
        weight > 0,
        do: {value, weight}
  end

  defp weighted(_, default, _value), do: default

  defp data({:compound, %{"entity" => {:compound, _}} = fields}), do: fields
  defp data(_), do: nil

  defp id({:string, id}), do: named(id)
  defp id(_), do: nil

  defp named(id), do: if(String.contains?(id, ":"), do: id, else: "minecraft:" <> id)

  defp integer(tag, default, least) do
    case NBT.to_integer(tag, 32) do
      value when is_integer(value) and value >= least -> value
      _ -> default
    end
  end

  @doc """
  The fields of a spawner set to spawn only `entity` (its compound's fields)
  from now on, as if new (`overrideEntityToSpawn`): both its configurations
  are written out with it, and what it did is forgotten.
  """
  def override(fields, entity) do
    %{normal: normal, ominous: ominous} = read(fields)
    only = &%{&1 | potentials: [{%{"entity" => {:compound, entity}}, 1}]}

    fields
    |> Map.take(
      ~w(id components target_cooldown_length required_player_range ejecting_loot_table)
    )
    |> Map.put("normal_config", write(only.(normal)))
    |> Map.put("ominous_config", write(only.(ominous)))
  end

  # `DIRECT_CODEC`: what the default says is left out.
  defp write(config) do
    floats = for {name, key} <- @float_fields, do: {name, key, &NBT.float/1}
    ints = for {name, key} <- @int_fields, do: {name, key, &{:int, &1}}

    rest = [
      {"spawn_potentials", :potentials, &entries(&1, fn data -> {:compound, data} end)},
      {"loot_tables_to_eject", :tables, &entries(&1, fn id -> {:string, id} end)},
      {"items_to_drop_when_ominous", :items, &{:string, &1}}
    ]

    {:compound,
     for({name, key, tag} <- floats ++ ints ++ rest, config[key] != @default[key], into: %{}) do
       {name, tag.(config[key])}
     end}
  end

  defp entries(list, tag) do
    NBT.list(
      for {value, weight} <- list,
          do: {:compound, %{"data" => tag.(value), "weight" => {:int, weight}}}
    )
  end
end
