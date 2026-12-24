defmodule Valimc.Storage.Anvil.Raids do
  @moduledoc """
  Vanilla's `raids` saved data (VMC-044e1) and ValiMC's raid records
  (`Valimc.World.Raids`), for export and import.

  The file is `dimensions/minecraft/<dimension>/data/minecraft/raids.dat`:
  gzip NBT `{data: {raids, next_id, tick}, DataVersion}`, each raid
  `Raid.MAP_CODEC`'s fields with its int `id`. Vanilla numbers raids by
  int; ValiMC names them by UUID. An export numbers the raids 1, 2, ... in
  UUID order; an import names vanilla's raid `n` by a UUID made from `n`
  (`uuid_of/2`), which is what a live raider's `RaidId` becomes too, and by
  which one in a preserved compound finds its raid again when the world is
  exported (`remap/2`). The unsaved parts of a record (the bar's players, the
  celebration, a cached spawn position, its members) start empty, as
  vanilla's loaded raid's do; its random starts from its id.
  """
  alias Valimc.Data.NBT
  alias Valimc.Storage.Schema
  alias Valimc.World.Dimension

  @statuses %{
    "ongoing" => :ongoing,
    "victory" => :victory,
    "loss" => :loss,
    "stopped" => :stopped
  }

  @doc "The raids file's path in a vanilla world."
  def path(dimension \\ :overworld),
    do: "dimensions/minecraft/#{dimension}/data/minecraft/raids.dat"

  @doc """
  ValiMC's raid `records` as vanilla's saved data, numbered in id order,
  with the `Raids` counter `tick`: `{root, %{uuid => int}}`.
  """
  def to_nbt(records, tick) do
    sorted = Enum.sort_by(records, & &1.id)
    ids = sorted |> Enum.with_index(1) |> Map.new(fn {r, n} -> {r.id, n} end)

    raids =
      for r <- sorted do
        {x, y, z} = r.center

        {:compound,
         %{
           "id" => {:int, ids[r.id]},
           "started" => {:byte, flag(r.started)},
           "active" => {:byte, flag(r.active)},
           "ticks_active" => {:long, r.ticks_active},
           "raid_omen_level" => {:int, r.omen_level},
           "groups_spawned" => {:int, r.groups_spawned},
           "cooldown_ticks" => {:int, r.cooldown},
           "post_raid_ticks" => {:int, r.post_raid},
           "total_health" => NBT.float(r.total_health),
           "group_count" => {:int, r.groups},
           "status" => {:string, Atom.to_string(r.status)},
           "center" => {:int_array, <<x::signed-32, y::signed-32, z::signed-32>>},
           "heroes_of_the_village" => NBT.list(for h <- r.heroes, do: {:int_array, h})
         }}
      end

    root =
      {:compound,
       %{
         "data" =>
           {:compound,
            %{
              "raids" => NBT.list(raids),
              "next_id" => {:int, max(map_size(ids), 1)},
              "tick" => {:int, tick}
            }},
         "DataVersion" => {:int, Schema.data_version()}
       }}

    {root, ids}
  end

  @doc "Write `records` as the raids file at `path` (crash-safely)."
  def write(path, records, tick) do
    {root, _} = to_nbt(records, tick)
    File.mkdir_p!(Path.dirname(path))
    Valimc.Storage.DurableFile.write(path, NBT.write_compressed(root, :gzip))
  end

  @doc """
  The raids of a vanilla world's raids file (`source` its directory) as
  records: `{:ok, [record]}`, `{:ok, []}` without one, `{:error, reason}`
  for a file ValiMC cannot read.
  """
  def read(source, dimension \\ :overworld) do
    case File.read(Path.join(source, path(dimension))) do
      {:error, :enoent} ->
        {:ok, []}

      {:ok, bytes} ->
        with {:ok, {:compound, root}} <- NBT.read_compressed(bytes, :gzip),
             {:compound, data} <- root["data"],
             {:ok, version} <- version(root) do
          if version > Schema.data_version(),
            do: {:error, {:newer_raids, version}},
            else: {:ok, Dimension.within(dimension, fn -> records(data["raids"]) end)}
        else
          {:error, _} = error -> error
          _ -> {:error, :invalid_raids}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp version(%{"DataVersion" => {:int, v}}), do: {:ok, v}
  defp version(_), do: {:ok, 1343}

  defp records({:list, {:compound, raids}}),
    do: for(raid <- raids, record = record(raid), record != nil, do: record)

  defp records(_), do: []

  # One vanilla raid as a record, nil if a field is missing.
  defp record(%{
         "id" => {:int, id},
         "started" => {:byte, started},
         "active" => {:byte, active},
         "ticks_active" => {:long, ticks},
         "raid_omen_level" => {:int, omen},
         "groups_spawned" => {:int, groups_spawned},
         "cooldown_ticks" => {:int, cooldown},
         "post_raid_ticks" => {:int, post_raid},
         "total_health" => {:float, <<health::float-32>>},
         "group_count" => {:int, groups},
         "status" => {:string, status},
         "center" => {:int_array, <<x::signed-32, y::signed-32, z::signed-32>>},
         "heroes_of_the_village" => heroes
       })
       when status in ~w(ongoing victory loss stopped) do
    record = Valimc.Native.raid_new(uuid_of(id), {x, y, z}, 2)

    %{
      record
      | started: started != 0,
        active: active != 0,
        ticks_active: ticks,
        omen_level: omen,
        groups_spawned: groups_spawned,
        cooldown: cooldown,
        post_raid: post_raid,
        total_health: health,
        groups: groups,
        status: Map.fetch!(@statuses, status),
        heroes: heroes(heroes)
    }
  end

  defp record(_), do: nil

  defp heroes({:list, {:int_array, list}}), do: for(<<_::128>> = h <- list, do: h)
  defp heroes(_), do: []

  @doc """
  The UUID an import names vanilla's raid `n` of a dimension by (name-based,
  version 3).
  """
  def uuid_of(n, dimension \\ Dimension.current()) do
    name = if dimension == :overworld, do: "minecraft:raids", else: "#{dimension}:raids"
    <<a::48, _::4, b::12, _::2, c::62>> = :crypto.hash(:md5, "#{name} #{n}")
    <<a::48, 3::4, b::12, 2::2, c::62>>
  end

  @doc """
  An exported entity compound with its `RaidId` (vanilla's raid int at
  import) renumbered by `ids` (`to_nbt/2`'s): dropped when its raid is no
  longer kept.
  """
  def remap({:compound, fields}, ids) do
    fields =
      case fields do
        %{"RaidId" => {:int, n}} ->
          case Map.fetch(ids, uuid_of(n)) do
            {:ok, id} -> Map.put(fields, "RaidId", {:int, id})
            :error -> Map.delete(fields, "RaidId")
          end

        _ ->
          fields
      end

    # A ravager's riders are raiders too.
    case fields do
      %{"Passengers" => {:list, {:compound, riders}}} ->
        riders = for r <- riders, {:compound, r} = remap({:compound, r}, ids), do: r
        {:compound, Map.put(fields, "Passengers", {:list, {:compound, riders}})}

      _ ->
        {:compound, fields}
    end
  end

  def remap(tag, _ids), do: tag

  defp flag(true), do: 1
  defp flag(false), do: 0
end
