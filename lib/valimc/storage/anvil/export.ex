defmodule Valimc.Storage.Anvil.Export do
  @moduledoc """
  Export a ValiMC world to vanilla 26.3 Anvil files (VMC-021e3).

  Every chunk a region holds beyond flat terrain (imported columns, edits,
  containers, items, preserved entities) becomes a full chunk in
  `dimensions/minecraft/overworld/region`: its blocks and biomes, its block
  entities (owned chests and furnaces written from their contents, preserved
  compounds while their block still creates their type) and the vanilla data the
  import kept (`chunk_extras`). Items, XP orbs (imported or from cooking, with
  their remaining count), boats, minecarts, the mobs of `Anvil.Entity` and
  preserved entities go to the matching `entities`
  region files. Vanilla generates every other chunk itself.

  Raids (VMC-044e1) go to the overworld's `raids` saved data
  (`Valimc.Storage.Anvil.Raids`), numbered in id order, and preserved
  raiders' `RaidId`s are renumbered to match; of ValiMC's own mobs only
  those `Anvil.Entity` reads and writes are exported yet, so its raiders are
  not. The scoreboard (VMC-052b), the command storages (VMC-053q1) and each
  player's statistics and advancements (VMC-052a and VMC-052c, `players/stats`
  and `players/advancements`) are written as vanilla's; the rest of a player is
  not exported yet.

  The vanilla world data an import kept (`vanilla/`: `level.dat`, world
  generation settings, game rules...) is written back, `level.dat` with the
  world's current spawn. A world that was never imported gets a new `level.dat`
  at its spawn and its generation settings (`world_gen_settings.dat`,
  VMC-028a), so vanilla generates the same world around it. Region files are written crash-safely (`RegionWriter`), one
  bounded task per vanilla region.

  Run with the server stopped, into a new or empty directory:

      mix valimc.export VALIMC_WORLD VANILLA_WORLD
      bin/valimc eval 'Valimc.Storage.Anvil.Export.cli(["VALIMC_WORLD", "VANILLA_WORLD"])'
  """
  alias Valimc.Data.Grid
  alias Valimc.Player.Advancements.Progress
  alias Valimc.Player.Statistics
  alias Valimc.Storage.Anvil.{Chunk, Entity, Raids, RegionWriter}
  alias Valimc.Data.NBT

  alias Valimc.World.{BlockEntities, Blocks, RegionStorage, Settings, Spec}
  alias Valimc.World.{BossBars, CommandStorage, ScheduledEvents}
  alias Valimc.World.Maps.MapFiles
  alias Valimc.World.Scoreboard.{Board, Saved}
  alias Valimc.Worldgen.GenSettings
  alias Valimc.Storage.{DataPack, Schema}

  @dimension "dimensions/minecraft/overworld"

  @doc "Export `source` into `destination`; returns a report or an error."
  def run(source, destination) do
    started = System.monotonic_time(:millisecond)

    with :ok <- empty(destination),
         {:ok, keys} <- region_keys(source),
         :ok <- File.mkdir_p(destination) do
      size = Grid.region_size()
      # The raids first: preserved raiders' `RaidId`s are renumbered by them.
      raids = raid_records(source, keys)
      ids = if raids != [], do: elem(Raids.to_nbt(raids, 0), 1)

      written =
        keys
        |> Enum.group_by(fn {rx, rz} ->
          {Integer.floor_div(rx * size, 32), Integer.floor_div(rz * size, 32)}
        end)
        |> Task.async_stream(&write_region(source, destination, ids, &1),
          ordered: false,
          timeout: :infinity
        )
        |> Enum.map(fn {:ok, result} -> result end)

      case for({region, {:error, reason}} <- written, do: {region, reason}) do
        [] ->
          with :ok <- write_world_data(source, destination),
               :ok <- write_raids(destination, raids),
               :ok <- write_scoreboard(source, destination),
               :ok <- CommandStorage.export_files(source, destination),
               :ok <- BossBars.export_file(source, destination),
               :ok <- MapFiles.export_files(source, destination),
               :ok <- write_players(source, destination),
               :ok <- write_level(source, destination),
               :ok <- write_settings(source, destination) do
            {:ok,
             %{
               regions: length(written),
               chunks: Enum.sum(for {_, {:ok, counts}} <- written, do: counts.chunks),
               entities: Enum.sum(for {_, {:ok, counts}} <- written, do: counts.entities),
               raids: length(raids),
               milliseconds: System.monotonic_time(:millisecond) - started
             }}
          end

        failures ->
          {:error, {:region_writes_failed, failures}}
      end
    end
  end

  defp empty(destination) do
    case File.ls(destination) do
      {:ok, []} -> :ok
      {:error, :enoent} -> :ok
      {:ok, _} -> {:error, :destination_not_empty}
      {:error, reason} -> {:error, reason}
    end
  end

  defp region_keys(source) do
    if File.dir?(source),
      do: RegionStorage.keys(source, :overworld),
      else: {:error, {:no_world, :enoent}}
  end

  # Every region's raids (`Valimc.World.Raids`' records), read offline.
  defp raid_records(source, keys) do
    keys
    |> Task.async_stream(
      fn key ->
        {:ok, stored} = RegionStorage.read(source, :overworld, key)
        Map.values(stored.raids)
      end,
      timeout: :infinity
    )
    |> Enum.flat_map(fn {:ok, records} -> records end)
  end

  # The raids as vanilla's saved data. A world with none writes no file (a
  # raider naming a raid vanilla does not have is in none).
  defp write_raids(_destination, []), do: :ok

  defp write_raids(destination, raids),
    do: Raids.write(Path.join(destination, Raids.path()), raids, 0)

  # The world's scoreboard; an empty one writes no file.
  defp write_scoreboard(source, destination) do
    case Saved.read(Saved.path(source)) do
      {:ok, board} when board == %Board{} -> :ok
      {:ok, board} -> Saved.write(Path.join(destination, Saved.vanilla_path()), board)
      error -> error
    end
  end

  # Each player's statistics and advancements, over the files an import kept
  # of them. A player without a criterion has no advancements file.
  defp write_players(source, destination) do
    for path <- Path.wildcard(Path.join([source, "players", "*.pose"])),
        {:ok, uuid} <- [path |> Path.basename(".pose") |> Base.decode16(case: :lower)],
        reduce: :ok do
      :ok ->
        with {:ok, _storage, player} <- Valimc.Player.Storage.read(source, uuid) do
          files =
            [{Statistics.file(uuid), Statistics.encode(player.statistics)}] ++
              if player.advancements != %{},
                do: [{Progress.file(uuid), Progress.encode(player.advancements)}],
                else: []

          Enum.reduce_while(files, :ok, fn {file, text}, :ok ->
            target = Path.join(destination, file)
            File.mkdir_p!(Path.dirname(target))

            case Valimc.Storage.DurableFile.write(target, text) do
              :ok -> {:cont, :ok}
              error -> {:halt, error}
            end
          end)
        end

      error ->
        error
    end
  end

  # One vanilla region: the chunks and entity chunks of its ValiMC regions.
  defp write_region(source, destination, ids, {region, keys}) do
    {chunks, entities} =
      Enum.reduce(keys, {%{}, %{}}, fn key, {chunks, entities} ->
        {c, e} = region_contents(source, key, ids)
        {Map.merge(chunks, c), Map.merge(entities, e)}
      end)

    dimension = Path.join(destination, @dimension)

    result =
      with :ok <- RegionWriter.write(Path.join(dimension, "region"), region, chunks),
           :ok <- write_entities(Path.join(dimension, "entities"), region, entities) do
        {:ok,
         %{chunks: map_size(chunks), entities: Enum.sum(Map.values(entities_count(entities)))}}
      end

    {region, result}
  rescue
    error -> {region, {:error, Exception.message(error)}}
  end

  defp write_entities(_dir, _region, entities) when map_size(entities) == 0, do: :ok

  defp write_entities(dir, region, entities) do
    chunks =
      Map.new(entities, fn {{cx, cz} = chunk, tags} ->
        root =
          {:compound,
           %{
             "DataVersion" => {:int, Schema.data_version()},
             "Position" => {:int_array, <<cx::signed-32, cz::signed-32>>},
             "Entities" => NBT.list(tags)
           }}

        {chunk, IO.iodata_to_binary(NBT.write(root))}
      end)

    RegionWriter.write(dir, region, chunks)
  end

  defp entities_count(entities),
    do: Map.new(entities, fn {chunk, tags} -> {chunk, length(tags)} end)

  # A ValiMC region's chunks (`chunk => nbt`) and entities (`chunk => [compound]`).
  defp region_contents(source, key, ids) do
    {:ok, stored} = RegionStorage.read(source, :overworld, key)
    {:ok, blocks} = Blocks.new(key, stored.cells, stored.columns)
    containers = stored.containers
    {:ok, preserved} = BlockEntities.new(stored.block_entities)
    %{chunk_extras: extras, entities: kept} = RegionStorage.extra(source, :overworld, key)
    # Of the other bodies (VMC-043a) only vehicles and the mobs of
    # `Anvil.Entity` are written to Anvil yet.
    records = Enum.filter(stored.items, &exported?/1)

    entities =
      Enum.reduce(kept, %{}, fn {chunk, nbt}, acc ->
        {:ok, {:compound, %{"Entities" => list}}} = NBT.read(nbt)
        list = if ids, do: Enum.map(elements(list), &Raids.remap(&1, ids)), else: elements(list)
        Map.update(acc, chunk, list, &(&1 ++ list))
      end)

    entities =
      Enum.reduce(records, entities, fn record, acc ->
        chunk = Grid.chunk_key(record.x, record.z)
        tag = entity_tag(record)
        Map.update(acc, chunk, [tag], &[tag | &1])
      end)

    holders =
      Enum.map(Map.keys(containers.entries), fn {x, _, z} -> Grid.chunk_key(x, z) end)

    exported =
      (Blocks.touched_chunks(blocks) ++ holders ++ Map.keys(entities))
      |> Enum.uniq()
      |> Map.new(fn chunk ->
        {chunk, chunk_nbt(blocks, chunk, containers, preserved, extras[chunk])}
      end)

    {exported, entities}
  end

  defp exported?(%{kind: kind, type: type}) when kind in [:object, :mob],
    do: Entity.written?(type)

  defp exported?(record), do: Map.get(record, :kind, :item) in [:item, :orb]

  # An entity record as vanilla saves it: an item, an XP orb (VMC-077h) or a body.
  defp entity_tag(%{kind: :orb} = orb) do
    saved =
      Map.get(orb, :saved, %{velocity: {0.0, 0.0, 0.0}, on_ground: false, no_gravity: false})

    motion = Map.get(orb, :motion) || %Valimc.Entity.ItemMotionState{}

    body =
      Map.merge(saved, %{
        position: {orb.x, orb.y, orb.z},
        age: orb.age,
        health: motion.health,
        fire_ticks: motion.fire_ticks,
        preserved: orb[:preserved]
      })

    Entity.orb_tag(orb.uuid, orb.value, orb.count, body)
  end

  defp entity_tag(%{kind: kind} = body) when kind in [:object, :mob], do: Entity.body_tag(body)
  defp entity_tag(record), do: Entity.item_tag(record)

  defp elements({:list, {:compound, entries}}), do: Enum.map(entries, &{:compound, &1})
  defp elements(_), do: []

  defp chunk_nbt(blocks, chunk, containers, preserved, extras) do
    {:ok, states, biomes} = Blocks.dump_column(blocks, chunk)

    owned =
      for {{x, _, z} = position, entry} <- containers.entries,
          Grid.chunk_key(x, z) == chunk,
          block = Blocks.get(blocks, position),
          Valimc.Blocks.block_entity(block) != nil,
          do: Valimc.World.StoredContainers.tag(position, block, entry)

    positions = BlockEntities.in_chunk(preserved, chunk)
    current = Blocks.get_many(blocks, positions)

    kept =
      for position <- positions,
          entry = BlockEntities.live(preserved, position, current[position]),
          entry != nil,
          {:ok, tag} = NBT.read(entry.nbt),
          do: tag

    extras =
      case extras do
        nil ->
          %{}

        nbt ->
          {:ok, {:compound, fields}} = NBT.read(nbt)
          fields
      end

    chunk
    |> Chunk.to_nbt(states, biomes, owned ++ kept, extras)
    |> NBT.write()
    |> IO.iodata_to_binary()
  end

  defp write_world_data(source, destination) do
    kept = Path.join(source, "vanilla")

    kept
    |> Path.join("**")
    |> Path.wildcard()
    |> Enum.filter(&(File.regular?(&1) and Path.basename(&1) != "level.dat"))
    |> Enum.reduce_while(:ok, fn path, :ok ->
      target = Path.join(destination, Path.relative_to(path, kept))
      File.mkdir_p!(Path.dirname(target))

      case Valimc.Storage.DurableFile.write(target, File.read!(path)) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # Generation settings (VMC-028a): an import's kept file is already written;
  # any other world gets its recorded settings (ValiMC's flat profile's when it
  # records none), so vanilla goes on generating the same world.
  defp write_settings(source, destination) do
    path = "data/minecraft/world_gen_settings.dat"

    if File.exists?(Path.join([source, "vanilla", path])) do
      :ok
    else
      with {:ok, spec} <- Spec.load(source),
           {:ok, root} <- GenSettings.to_nbt(Spec.settings(spec)) do
        File.mkdir_p!(Path.dirname(Path.join(destination, path)))

        Valimc.Storage.DurableFile.write(
          Path.join(destination, path),
          NBT.write_compressed(root, :gzip)
        )
      end
    end
  end

  # The kept level.dat with the world's current spawn; a world never imported
  # gets a new one, initialized at its spawn.
  defp write_level(source, destination) do
    with {:ok, bytes} <- File.read(Path.join([source, "vanilla", "level.dat"])),
         {:ok, {:compound, %{"Data" => {:compound, data}} = root}} <-
           NBT.read_compressed(bytes, :gzip) do
      spawn =
        case Settings.read(source) do
          {:ok, %{spawn: spawn}} ->
            {:compound, fields} = Map.get(data, "spawn", {:compound, %{}})
            {:compound, Map.merge(fields, spawn_fields(spawn))}

          _ ->
            data["spawn"]
        end

      data = if spawn, do: Map.put(data, "spawn", spawn), else: data
      data = Map.put(data, "DataPacks", DataPack.export(source, destination))
      time = NBT.to_integer(Map.get(data, "Time", {:long, 0}), 64)
      :ok = ScheduledEvents.export_file(source, destination, time)
      level = NBT.write_compressed({:compound, Map.put(root, "Data", {:compound, data})}, :gzip)
      Valimc.Storage.DurableFile.write(Path.join(destination, "level.dat"), level)
    else
      {:error, :enoent} -> new_level(source, destination)
      {:error, _} = error -> error
      _ -> {:error, :invalid_level_dat}
    end
  end

  # `PrimaryLevelData` of a new world as a dedicated server saves it, with the
  # world's spawn and default game mode; vanilla fills what it omits.
  defp new_level(source, destination) do
    {:ok, saved} = Settings.read(source)
    %{spawn: spawn, default_game_mode: mode} = Map.merge(Settings.defaults(), saved)

    version = Schema.data_version()

    game_type =
      Enum.find_index(
        ~w(survival creative adventure spectator)a,
        &(&1 == mode)
      )

    data = %{
      "DataVersion" => {:int, version},
      "Version" =>
        {:compound,
         %{
           "Id" => {:int, version},
           "Name" => {:string, Valimc.Data.Version.minecraft()},
           "Series" => {:string, "main"},
           "Snapshot" => {:byte, 0}
         }},
      "version" => {:int, 19_133},
      "version_history" => {:list, {:int, [version]}},
      "LevelName" => {:string, "world"},
      "GameType" => {:int, game_type},
      "initialized" => {:byte, 1},
      "allowCommands" => {:byte, 0},
      "WasModded" => {:byte, 0},
      "ServerBrands" => {:list, {:string, ["ValiMC"]}},
      "DataPacks" => DataPack.export(source, destination),
      "spawn" => {:compound, spawn_fields(spawn)}
    }

    :ok = ScheduledEvents.export_file(source, destination, 0)
    level = NBT.write_compressed({:compound, %{"Data" => {:compound, data}}}, :gzip)
    Valimc.Storage.DurableFile.write(Path.join(destination, "level.dat"), level)
  end

  # `RespawnData`'s fields as `level.dat` keeps them.
  defp spawn_fields(%{dimension: dimension, position: {x, y, z}, yaw: yaw, pitch: pitch}) do
    %{
      "dimension" => {:string, Valimc.World.Dimension.name(dimension)},
      "pos" => {:int_array, <<x::signed-32, y::signed-32, z::signed-32>>},
      "yaw" => {:float, <<yaw::float-32>>},
      "pitch" => {:float, <<pitch::float-32>>}
    }
  end

  @doc "Command-line entry: prints the report; exits non-zero on failure."
  def cli([source, destination]) do
    Valimc.Protocol.Data.load!()
    Valimc.Data.BlockFacts.install!()

    source = Path.expand(source)

    case Valimc.Storage.WorldFolder.with_open(source, fn ->
           run(source, Path.expand(destination))
         end) do
      {:ok, report} ->
        IO.puts(
          "Exported #{report.chunks} chunks and #{report.entities} entities into " <>
            "#{report.regions} region files in #{report.milliseconds} ms"
        )

      {:error, reason} ->
        IO.puts(:stderr, "Export failed: #{inspect(reason)}")
        System.halt(1)
    end
  end

  def cli(_) do
    IO.puts(:stderr, "usage: Valimc.Storage.Anvil.Export.cli([valimc_world, vanilla_world])")
    System.halt(2)
  end
end
