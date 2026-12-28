defmodule Valimc.Storage.Anvil.Import do
  @moduledoc """
  Import a vanilla world into a new ValiMC world directory (VMC-021d). Region and
  entity chunks of older versions are upgraded first, as vanilla's data fixers
  upgrade them (`Valimc.Storage.DataFix`, VMC-028d).

  Every full chunk of the overworld, the Nether and the End (VMC-055b3) becomes a
  column image in its ValiMC region's checkpoint (`RegionStorage.import/4`);
  chunks of other statuses are left out (the overworld shows flat terrain
  there, the others generate). A chunk from before 26.4 has a biome for every four
  blocks; those of each block are made of them and of the chunks around it, with the
  world's seed, as vanilla makes them. At the edge of what the world has, where
  vanilla would first generate the next chunk's, the nearest of its own stand in. The
  spawn comes from `level.dat`.

  The world is never in memory at once (VMC-055b2). A vanilla region file holds
  whole ValiMC regions, so each is converted and written by a task of its own, as
  many at a time as there are cores. An entity that lies outside the region
  file it is saved in goes to the one it lies in: a first pass over the entity
  files writes those to a spool on disk, which that region's task reads.

  Block entities (VMC-021e1, `Valimc.Storage.Anvil.BlockEntity`): containers
  ValiMC can hold become owned ones; the others are preserved with their
  compounds. The rest of each chunk's data (structures, pending ticks, post
  processing...) is kept for export as the region's `chunk_extras`.

  Entities (`Valimc.Storage.Anvil.Entity`) become records in the region their
  position falls in, riders in their vehicle's; a UUID a region file repeats
  is skipped, as vanilla skips it. Every entity ValiMC does not run or cannot
  hold is preserved per chunk for export, and so is one whose reading fails,
  which is logged and reported.
  The players (`Valimc.Storage.Anvil.Players`) and what the world saves beside
  them (`Valimc.Storage.Anvil.WorldData`, VMC-055c) become ValiMC's: time, weather,
  rules, borders, the dragon fight and the rest, with the raids (VMC-044e1), the
  scoreboard (VMC-052b), the command storages (VMC-053q1), the boss bars and maps,
  and the data packs and scheduled functions (VMC-053r1). A file of them that does
  not read is left aside: logged, reported and kept, and ValiMC starts without it.

  The other files of the world, and those that hold more than ValiMC does, are kept
  under `vanilla/` for export. The world's generation settings are also recorded in
  `world.json` (VMC-028a), so clients get its hashed seed and `/seed` its seed. Each
  imported chunk is lit alone and keeps that light in its column image (VMC-077c), as
  a generated chunk does; vanilla's stored light is not read. POI files are not
  imported: ValiMC finds them by their blocks.

  Run with the server stopped, into a new or empty directory:

      mix valimc.import VANILLA_WORLD VALIMC_WORLD
      bin/valimc eval 'Valimc.Storage.Anvil.Import.cli(["VANILLA_WORLD", "VALIMC_WORLD"])'
  """
  require Logger

  alias Valimc.Data.Grid
  alias Valimc.Storage.Anvil.{BlockEntity, Chunk, Entity, Players, Raids, RegionFile, WorldData}
  alias Valimc.Data.NBT
  alias Valimc.Native

  alias Valimc.World.{BlockEntities, Blocks, Containers, RegionStorage, Spec}
  alias Valimc.World.{BossBars, CommandStorage, ScheduledEvents}
  alias Valimc.World.Maps.MapFiles
  alias Valimc.World.Scoreboard.{Board, Saved}
  alias Valimc.World.StoredContainers
  alias Valimc.Storage.{DataFix, DataPack, PackRegistries, WorldFolder}
  alias Valimc.Worldgen.GenSettings
  alias Valimc.World.Dimension

  # Where entities wait that lie outside their region file, while importing.
  @spool "import.tmp"
  @max_errors 20

  @doc "Import `source` into `destination`; returns a report or an error."
  def run(source, destination) do
    started = System.monotonic_time(:millisecond)

    with :ok <- empty(destination),
         {:ok, spawn, level} <- read_level(source) do
      File.mkdir_p!(destination)
      :ok = DataPack.import(source, destination, level)
      :ok = PackRegistries.open!(destination)
      settings = read_settings(source)
      generator = imported_generator(settings)
      # What does not read stays with what is kept, and the rest is imported.
      {raids, aside} = read_raids(source)
      {fight, aside} = read_fight(source, generator, aside)
      players = Players.import(source, destination, spawn)
      spool = Path.join(destination, @spool)

      with {:ok, jobs} <- jobs(source, raids, fight) do
        jobs = for job <- jobs, do: Map.put(job, :seed, Map.get(generator, "seed", 0))

        strays =
          jobs
          |> Enum.filter(& &1.entities)
          |> Task.async_stream(&strays/1, timeout: :infinity)
          |> Enum.flat_map(fn {:ok, strays} -> spool(strays, spool) end)

        left = Enum.flat_map(players.left, &spool(left_behind(&1), spool))

        # A region nothing else is saved in, but an entity lies in.
        jobs = Enum.uniq_by(jobs ++ strays ++ left, &{&1.dimension, &1.region})

        totals =
          jobs
          |> Task.async_stream(&import_region(&1, spool, destination),
            ordered: false,
            timeout: :infinity
          )
          |> Enum.reduce(empty_report(), fn {:ok, report}, totals ->
            add_report(totals, report)
          end)

        File.rm_rf!(spool)

        case totals.failures do
          [] ->
            :ok = Spec.write(destination, generator)

            data = WorldData.import(source, destination, level, spawn)
            aside = aside ++ import_files(source, destination)

            for {file, reason} <- aside ++ data,
                do: Logger.warning("#{file} is left aside: #{inspect(reason)}")

            left = for {file, _} <- aside, do: file
            :ok = keep_world_data(source, Path.join(destination, "vanilla"), left)
            errors = players.errors ++ aside ++ data

            {:ok,
             totals
             |> add_report(%{errors: errors, error_count: length(errors)})
             |> Map.delete(:failures)
             |> Map.merge(%{
               spawn: spawn.position,
               players: players.players,
               raids: raids |> Map.values() |> Enum.concat() |> length(),
               milliseconds: System.monotonic_time(:millisecond) - started
             })}

          failures ->
            {:error, {:region_writes_failed, failures}}
        end
      end
    end
  end

  # The files ValiMC keeps in vanilla's own form: `[{file, reason}]` for those
  # that do not read.
  defp import_files(source, destination) do
    results = [
      {Saved.vanilla_path(), fn -> import_scoreboard(source, destination) end},
      {"data/*/command_storage.dat", fn -> CommandStorage.import_files(source, destination) end},
      {BossBars.vanilla_path(), fn -> BossBars.import_file(source, destination) end},
      {ScheduledEvents.vanilla_path(),
       fn -> ScheduledEvents.import_file(source, destination) end},
      {MapFiles.vanilla_path(), fn -> MapFiles.import_files(source, destination) end}
    ]

    for {file, import} <- results, {:error, reason} <- [attempt(import)], do: {file, reason}
  end

  defp import_scoreboard(source, destination) do
    with {:ok, board} <- Saved.read(Path.join(source, Saved.vanilla_path())) do
      if board != %Board{}, do: Saved.write(Saved.path(destination), board), else: :ok
    end
  end

  defp attempt(import) do
    import.()
  rescue
    error -> {:error, {:unreadable, Exception.message(error)}}
  end

  defp empty(destination) do
    case File.ls(destination) do
      {:error, :enoent} ->
        :ok

      {:ok, names} ->
        # A world opened for this import holds only its folder's own files.
        if names -- WorldFolder.files() == [], do: :ok, else: {:error, :destination_not_empty}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # `level.dat`'s spawn and its data.
  defp read_level(source) do
    with {:ok, bytes} <- File.read(Path.join(source, "level.dat")),
         {:ok, level} <- NBT.read_compressed(bytes, :gzip),
         {:ok, _} <- DataFix.readable(:level, level),
         {:compound, %{"Data" => {:compound, data}}} <- level,
         {:compound, spawn} <- data["spawn"],
         {:int_array, <<x::signed-32, y::signed-32, z::signed-32>>} <- spawn["pos"] do
      angle = fn
        {:float, <<angle::float-32>>} -> angle
        _ -> 0.0
      end

      dimension =
        with {:string, name} <- spawn["dimension"],
             {:ok, dimension} <- Valimc.World.Dimension.parse(name),
             do: dimension,
             else: (_ -> :overworld)

      {:ok,
       %{
         dimension: dimension,
         position: {x, y, z},
         yaw: angle.(spawn["yaw"]),
         pitch: angle.(spawn["pitch"])
       }, data}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_level_dat}
    end
  end

  # The imported world's generator (VMC-028a): the settings of its
  # `world_gen_settings.dat` (`root`; nil without one, ValiMC's flat profile),
  # or why ValiMC cannot read them. Imports keep flat terrain outside their
  # imported chunks.
  defp imported_generator(nil), do: %{"type" => "flat"}

  defp imported_generator(root) do
    case GenSettings.from_nbt(root) do
      {:ok, %{"seed" => seed} = settings} ->
        %{"type" => "imported", "seed" => seed, "settings" => settings}

      {:error, reason} ->
        %{"type" => "imported", "unreadable" => inspect(reason)}
    end
  end

  # `world_gen_settings.dat`'s root (VMC-028a), nil when the world has none or
  # it does not read.
  defp read_settings(source) do
    with {:ok, bytes} <- File.read(Path.join(source, "data/minecraft/world_gen_settings.dat")),
         {:ok, root} <- NBT.read_compressed(bytes, :gzip) do
      root
    else
      _ -> nil
    end
  end

  # ## Its regions

  # A job for each vanilla region that holds something, by dimension: its chunk
  # and entity files, the raids centred in it and the dragon `fight` of the End's
  # first. The overworld must have a folder.
  defp jobs(source, raids, fight) do
    jobs =
      for dimension <- Dimension.ids() do
        dir = Path.join([source, "dimensions", "minecraft", Atom.to_string(dimension)])
        chunks = region_files(Path.join(dir, "region"))
        entities = region_files(Path.join(dir, "entities"))
        raids = Enum.group_by(raids[dimension], &raid_region/1)

        fights = if fight != nil and dimension == :the_end, do: %{{0, 0} => fight}, else: %{}
        found = Enum.flat_map([chunks, entities, raids, fights], &Map.keys/1)

        for region <- Enum.uniq(found) do
          %{
            dimension: dimension,
            region: region,
            chunks: chunks[region],
            entities: entities[region],
            raids: raids[region] || [],
            fight: fights[region]
          }
        end
      end

    if File.dir?(Path.join(source, "dimensions/minecraft/overworld/region")),
      do: {:ok, Enum.concat(jobs)},
      else: {:error, :no_overworld_regions}
  end

  # Each dimension's raids, and `{file, reason}` of those that do not read.
  defp read_raids(source) do
    Enum.reduce(Dimension.ids(), {%{}, []}, fn dimension, {raids, aside} ->
      case attempt(fn -> Raids.read(source, dimension) end) do
        {:ok, records} -> {Map.put(raids, dimension, records), aside}
        {:error, why} -> {Map.put(raids, dimension, []), [{Raids.path(dimension), why} | aside]}
      end
    end)
  end

  defp read_fight(source, generator, aside) do
    case WorldData.fight(source, Map.get(generator, "seed", 0)) do
      {:ok, fight} -> {fight, aside}
      {:error, unread} -> {nil, [unread | aside]}
    end
  end

  defp raid_region(%{center: {x, _, z}}), do: region_of(x, z)

  defp region_of(x, z), do: {Integer.floor_div(floor(x), 512), Integer.floor_div(floor(z), 512)}

  defp region_files(dir) do
    case File.ls(dir) do
      {:ok, names} ->
        for name <- names,
            {:ok, region} <- [RegionFile.coords(name)],
            into: %{},
            do: {region, Path.join(dir, name)}

      {:error, _} ->
        %{}
    end
  end

  # The entities of a job's file that lie in other regions, by region.
  defp strays(job) do
    %{live: live} = Dimension.within(job.dimension, fn -> convert_entities(job, :strays) end)
    {job.dimension, live |> Enum.group_by(& &1.region) |> Map.to_list()}
  end

  # A vehicle ValiMC does not run that a player left the game in: it stays, kept
  # in the chunk it is in.
  defp left_behind({dimension, {x, z}, tag}),
    do: {dimension, [{region_of(x, z), [{:preserved, {Grid.chunk_key(x, z), tag}}]}]}

  # Written to those regions' spools: the regions' jobs.
  defp spool({dimension, strays}, spool) do
    for {region, strays} <- strays do
      File.mkdir_p!(spool)
      bytes = :erlang.term_to_binary(strays)
      path = spool_path(spool, dimension, region)
      File.write!(path, [<<byte_size(bytes)::64>>, bytes], [:append])
      %{dimension: dimension, region: region, chunks: nil, entities: nil, raids: [], fight: nil}
    end
  end

  defp spool_path(spool, dimension, {x, z}), do: Path.join(spool, "#{dimension}.#{x}.#{z}")

  defp spooled(spool, %{dimension: dimension, region: region}) do
    case File.read(spool_path(spool, dimension, region)) do
      {:ok, bytes} -> spooled(bytes)
      {:error, :enoent} -> []
    end
  end

  defp spooled(<<size::64, bytes::binary-size(size), rest::binary>>),
    do: :erlang.binary_to_term(bytes) ++ spooled(rest)

  defp spooled(<<>>), do: []

  defp import_region(job, spool, destination) do
    Dimension.within(job.dimension, fn ->
      converted = convert(job)
      found = convert_entities(job, :own)
      {left, strays} = Enum.split_with(spooled(spool, job), &match?({:preserved, _}, &1))
      preserved = found.preserved ++ Enum.map(left, &elem(&1, 1))
      live = once(found.live ++ strays)
      groups = groups(converted.chunks, live, preserved, job)

      written =
        for group <- groups, do: write_region(destination, job.dimension, group)

      errors = converted.errors ++ found.errors

      %{
        regions: length(written),
        chunks: length(converted.chunks),
        contents:
          Enum.reduce(written, %{}, fn {_, _, counts}, acc -> add_counts(acc, counts) end),
        skipped: converted.skipped,
        errors: Enum.take(errors, @max_errors),
        error_count: length(errors),
        failures: for({key, {:error, reason}, _} <- written, do: {job.dimension, key, reason})
      }
    end)
  end

  defp empty_report,
    do: %{
      regions: 0,
      chunks: 0,
      contents: %{},
      skipped: %{},
      errors: [],
      error_count: 0,
      failures: []
    }

  defp add_report(totals, report) do
    Map.merge(totals, report, fn
      key, a, b when key in [:contents, :skipped] -> add_counts(a, b)
      :errors, a, b -> Enum.take(a ++ b, @max_errors)
      :failures, a, b -> a ++ b
      _, a, b -> a + b
    end)
  end

  defp add_counts(a, b), do: Map.merge(a, b, fn _, a, b -> a + b end)

  # ## Its entities

  # A job's stored entities: `live`, each entity's records (its own first, then
  # its riders') with the region it lies in, and `preserved`, `{chunk,
  # compound}`. `:own` gives those that lie in the file's region, `:strays` the
  # live ones that do not.
  defp convert_entities(%{entities: nil}, _which), do: %{live: [], preserved: [], errors: []}

  defp convert_entities(job, which) do
    none = %{live: [], preserved: [], errors: []}

    case RegionFile.chunks(job.entities) do
      {:ok, chunks} ->
        found =
          Enum.reduce(chunks, none, fn {pos, result}, acc ->
            # Its place in the file is its chunk, whatever `Position` it names.
            with {:ok, bytes} <- result,
                 {:ok, tag} <- NBT.read(bytes),
                 {:ok, {:compound, root}} <-
                   upgrade(:entities, tag, job.dimension) do
              Enum.reduce(stored(root["Entities"]), acc, &entity(&1, pos, job, which, &2))
            else
              :absent -> acc
              {:error, reason} -> %{acc | errors: [{pos, reason} | acc.errors]}
            end
          end)

        %{found | live: Enum.reverse(found.live), preserved: Enum.reverse(found.preserved)}

      {:error, reason} ->
        %{none | errors: [{job.entities, reason}]}
    end
  end

  # A compound that breaks its upgrade is an error, as one that does not read.
  defp upgrade(kind, tag, dimension) do
    DataFix.upgrade(kind, tag, Dimension.name(dimension))
  rescue
    error -> {:error, {:unreadable, Exception.message(error)}}
  end

  defp stored({:list, {:compound, entries}}), do: Enum.map(entries, &{:compound, &1})
  defp stored(_none), do: []

  defp entity(tag, chunk, job, which, acc) do
    region = lies_in(tag, job.region)

    if which == :strays and region == job.region do
      acc
    else
      case {Entity.convert(tag), which} do
        {{:live, _elsewhere}, :own} when region != job.region ->
          acc

        {{:live, records}, _} ->
          %{acc | live: [%{region: region, records: records} | acc.live]}

        {_, :strays} ->
          acc

        {:preserve, :own} ->
          %{acc | preserved: [{chunk, tag} | acc.preserved]}

        {{:error, message}, :own} ->
          Logger.warning(
            "An entity of chunk #{inspect(chunk)} of #{job.dimension} could not be read and " <>
              "is kept aside for an export: #{message}"
          )

          %{
            acc
            | preserved: [{chunk, tag} | acc.preserved],
              errors: [{chunk, {:unreadable_entity, message}} | acc.errors]
          }
      end
    end
  end

  defp lies_in(
         {:compound, %{"Pos" => {:list, {:double, [<<x::float-64>>, _, <<z::float-64>>]}}}},
         _
       ),
       do: region_of(x, z)

  defp lies_in(_tag, region), do: region

  # Each UUID once, the first; without what rode a repeated one.
  defp once(live) do
    {records, _} =
      Enum.flat_map_reduce(live, MapSet.new(), fn %{records: records}, seen ->
        if hd(records).uuid in seen do
          {[], seen}
        else
          {kept, seen} =
            Enum.flat_map_reduce(records, seen, fn record, seen ->
              if record.uuid in seen,
                do: {[], seen},
                else: {[record], MapSet.put(seen, record.uuid)}
            end)

          {[kept], seen}
        end
      end)

    records
  end

  # `{ValiMC region, its part of the job}`.
  defp groups(chunks, live, preserved, job) do
    of = fn {x, _, z} -> Grid.region_key(Grid.chunk_key(x, z)) end

    parts =
      [
        chunks: Enum.group_by(chunks, &Grid.region_key(&1.chunk)),
        live: Enum.group_by(live, fn [%{x: x, y: y, z: z} | _] -> of.({x, y, z}) end),
        preserved: Enum.group_by(preserved, fn {chunk, _} -> Grid.region_key(chunk) end),
        raids: Enum.group_by(job.raids, &of.(&1.center)),
        fight: if(job.fight, do: %{{0, 0} => job.fight}, else: %{})
      ]

    keys = for {_, groups} <- parts, key <- Map.keys(groups), uniq: true, do: key
    for key <- keys, do: {key, Map.new(parts, fn {part, groups} -> {part, groups[key] || []} end)}
  end

  # ## Its chunks

  # A region file: column images of its full chunks, skipped statuses, errors.
  defp convert(%{chunks: nil}), do: %{chunks: [], skipped: %{}, errors: []}

  defp convert(%{chunks: path, dimension: dimension} = job) do
    none = %{chunks: [], noise: %{}, skipped: %{}, errors: []}

    with {:ok, chunks} <- RegionFile.chunks(path) do
      {found, _cache} =
        Enum.reduce(chunks, {none, %{}}, fn
          {_pos, :absent}, acc ->
            acc

          {pos, result}, {acc, cache} ->
            with {:ok, bytes} <- result,
                 {:ok, tag} <- NBT.read(bytes),
                 {:ok, tag} <- upgrade(:chunk, tag, dimension) do
              {column, cache} = column(tag, cache)
              {read(acc, pos, column, tag), cache}
            else
              error -> {read(acc, pos, error, nil), cache}
            end
        end)

      {chunks, _around} =
        Enum.map_reduce(found.chunks, {%{job.region => found.noise}, job}, &biomes/2)

      Enum.reduce(chunks, %{found | chunks: []}, &add/2)
    else
      {:error, reason} -> %{none | errors: [{path, reason}]}
    end
  end

  defp column(tag, cache) do
    Chunk.column(tag, cache)
  rescue
    error -> {{:error, {:unreadable, Exception.message(error)}}, cache}
  end

  # Its place in the file is its own, as vanilla loads it.
  defp read(acc, pos, {:ok, column}, {:compound, root} = tag) do
    entry = %{
      chunk: pos,
      sections: column.sections,
      noise: column.noise,
      block_entities: block_entity_tags(root["block_entities"]),
      inhabited: with({:long, ticks} <- root["InhabitedTime"], do: ticks, else: (_ -> 0)),
      extras: extras(root)
    }

    %{acc | chunks: [entry | acc.chunks], noise: Map.put(acc.noise, pos, Chunk.noise(tag))}
  end

  defp read(acc, _pos, {:skip, status}, _tag),
    do: %{acc | skipped: Map.update(acc.skipped, status, 1, &(&1 + 1))}

  defp read(acc, pos, {:error, reason}, _tag),
    do: %{acc | errors: [{pos, reason} | acc.errors]}

  # An upgraded chunk with its biomes per block. `noise` is what each region file has
  # had read of it; one beside the job's is read when a chunk at its side asks.
  defp biomes(%{noise: false} = entry, acc), do: {entry, acc}

  defp biomes(%{chunk: {cx, cz}} = entry, {noise, job}) do
    around = for x <- -1..1, z <- -1..1, do: {cx + x, cz + z}

    noise =
      Enum.reduce(around, noise, fn chunk, noise ->
        Map.put_new_lazy(noise, file_of(chunk), fn -> beside(file_of(chunk), job) end)
      end)

    around = for chunk <- around, do: Map.get(noise[file_of(chunk)], chunk, <<>>)
    {first, count} = Dimension.section_window()
    window = {first - 4, count}

    entry =
      with {:ok, made} <- Native.upscale_biomes(job.seed, entry.chunk, window, around) do
        {below, rest} = Enum.split(entry.sections, first)

        sections =
          below ++
            Enum.zip_with(made, rest, fn {ids, data, bits}, {states, cells, n, _, _, _} ->
              {states, cells, n, ids, data, bits}
            end) ++ Enum.drop(rest, count)

        %{entry | sections: sections}
      else
        {:error, reason} -> %{entry | sections: {:error, reason}}
      end

    {entry, {noise, job}}
  end

  defp file_of({cx, cz}), do: {Integer.floor_div(cx, 32), Integer.floor_div(cz, 32)}

  # The noise biomes of the chunks of the region file `{x, z}` at the side of the job's.
  defp beside({x, z}, %{region: {rx, rz}, dimension: dimension} = job) do
    path = Path.join(Path.dirname(job.chunks), "r.#{x}.#{z}.mca")

    near = fn {cx, cz} ->
      cx in (rx * 32 - 1)..(rx * 32 + 32) and cz in (rz * 32 - 1)..(rz * 32 + 32)
    end

    case RegionFile.chunks(path, near) do
      {:ok, chunks} ->
        for {pos, {:ok, bytes}} <- chunks,
            {:ok, tag} <- [NBT.read(bytes)],
            {:ok, tag} <- [upgrade(:chunk, tag, dimension)],
            into: %{},
            do: {pos, Chunk.noise(tag)}

      {:error, _} ->
        %{}
    end
  end

  defp add(%{chunk: chunk, sections: sections} = entry, acc) do
    with [_ | _] <- sections,
         {:ok, image} <- Native.column_image_of(sections),
         {:ok, image} <- Native.light_column_image(image, Dimension.facts().sky_light) do
      entry = entry |> Map.drop([:sections, :noise]) |> Map.put(:image, image)
      %{acc | chunks: [entry | acc.chunks]}
    else
      {:error, reason} -> %{acc | errors: [{chunk, reason} | acc.errors]}
    end
  end

  # World data ValiMC does not model, kept for export (VMC-021e3): everything but
  # chunk storage (region, entities and POI files), the lock and backups.
  # `aside` names those of ValiMC's own files that did not read.
  defp keep_world_data(source, kept, aside) do
    own =
      [Saved.vanilla_path(), BossBars.vanilla_path(), ScheduledEvents.vanilla_path()] ++
        Enum.map(Dimension.ids(), &Raids.path/1)

    source
    |> Path.join("**")
    |> Path.wildcard(match_dot: false)
    |> Enum.filter(&File.regular?/1)
    |> Enum.reject(fn path ->
      Path.extname(path) in [".mca", ".mcc"] or
        Path.basename(path) in ["session.lock", "level.dat_old"] or
        Path.relative_to(path, source) in (own -- aside) or
        String.starts_with?(Path.relative_to(path, source), "datapacks/")
    end)
    |> Enum.each(fn path ->
      target = Path.join(kept, Path.relative_to(path, source))
      File.mkdir_p!(Path.dirname(target))
      File.cp!(path, target)
    end)
  end

  defp block_entity_tags({:list, {:compound, entries}}), do: Enum.map(entries, &{:compound, &1})
  defp block_entity_tags(_), do: []

  # Chunk data ValiMC does not model, kept for export: structures, pending ticks,
  # post processing... Sections, heightmaps and light are rebuilt.
  # So are the biomes an upgraded one has to have made again.
  @modelled ~w(sections block_entities Heightmaps xPos yPos zPos status retrogen DataVersion
               isLightOn InhabitedTime)
  defp extras(root), do: IO.iodata_to_binary(NBT.write({:compound, Map.drop(root, @modelled)}))

  # One ValiMC region: its column images, block entities as owned containers or
  # preserved compounds, and chunk extras, written as one checkpoint.
  defp write_region(destination, dimension, {key, %{chunks: chunks} = group}) do
    images = Map.new(chunks, &{&1.chunk, &1.image})
    {:ok, blocks} = Blocks.new(key, %{}, images)

    {containers, preserved, counts} =
      for %{chunk: chunk, block_entities: tags} <- chunks,
          tag <- tags,
          reduce: {%Containers{}, %{}, %{}} do
        {containers, preserved, counts} ->
          place(key, chunk, blocks, tag, containers, preserved, counts)
      end

    records = Enum.concat(group.live)
    stored = Enum.group_by(group.preserved, &elem(&1, 0), &elem(&1, 1))
    counts = counts |> bump(:entities, length(records)) |> preserved(group.preserved)

    parts = %{
      columns: images,
      block_entities: preserved,
      chunk_extras: Map.new(chunks, &{&1.chunk, &1.extras}),
      entities: Map.new(stored, fn {chunk, tags} -> {chunk, nbt_entities(tags)} end),
      items: records,
      inhabited: for(%{inhabited: t} = c <- chunks, t > 0, into: %{}, do: {c.chunk, t})
    }

    parts =
      if group.raids == [],
        do: parts,
        else: Map.put(parts, :raids, Map.new(group.raids, &{&1.id, &1}))

    parts = if group.fight == [], do: parts, else: Map.put(parts, :arena, group.fight)

    result =
      with {:ok, parts} <- container_part(containers, parts),
           {:ok, _} <- BlockEntities.new(preserved),
           do: RegionStorage.import(destination, dimension, key, parts)

    {key, result, counts}
  end

  defp preserved(counts, []), do: counts
  defp preserved(counts, entities), do: bump(counts, :entities_preserved, length(entities))

  defp nbt_entities(tags),
    do: IO.iodata_to_binary(NBT.write({:compound, %{"Entities" => NBT.list(tags)}}))

  defp container_part(%Containers{} = containers, parts)
       when containers == %Containers{},
       do: {:ok, parts}

  defp container_part(containers, parts), do: {:ok, Map.put(parts, :containers, containers)}

  defp place(key, chunk, blocks, tag, containers, preserved, counts) do
    {position, tag} = BlockEntity.position(tag, chunk)
    {_, y, _} = position
    state = if Valimc.World.Chunk.valid_y?(y), do: Blocks.get(blocks, position)

    case state && BlockEntity.convert(tag, state) do
      {:ok, ^position, held} ->
        case StoredContainers.own(containers, key, position, held) do
          {:ok, containers, _} ->
            {containers, preserved, bump(counts, :containers)}

          _ ->
            locked = Valimc.Blocks.block_entity(state) != nil

            case BlockEntities.encode_nbt(tag) do
              {:ok, nbt} ->
                type = Valimc.Blocks.BlockEntityTypes.type_id(state)

                {containers, Map.put(preserved, position, {type, nbt}),
                 bump(counts, if(locked, do: :locked, else: :preserved))}

              {:error, _} ->
                {containers, preserved, bump(counts, :dropped)}
            end
        end

      _ ->
        {containers, preserved, bump(counts, :dropped)}
    end
  end

  defp bump(counts, key, n \\ 1), do: Map.update(counts, key, n, &(&1 + n))

  @doc "Command-line entry: prints the report; exits non-zero on failure."
  def cli([source, destination]) do
    Valimc.Protocol.Data.load!()
    Valimc.Data.BlockFacts.install!()

    destination = Path.expand(destination)

    case WorldFolder.with_open(destination, fn -> run(Path.expand(source), destination) end) do
      {:ok, report} ->
        IO.puts(
          "Imported #{report.chunks} chunks into #{report.regions} regions and " <>
            "#{report.players} players in #{report.milliseconds} ms"
        )

        IO.puts("Skipped (not full): #{inspect(report.skipped)}; errors: #{report.error_count}")
        IO.puts("Block entities and entities: #{inspect(report.contents)}")
        if report.errors != [], do: IO.puts("First errors: #{inspect(report.errors)}")
        IO.puts("Spawn: #{inspect(report.spawn)}")

      {:error, reason} ->
        IO.puts(:stderr, "Import failed: #{inspect(reason)}")
        System.halt(1)
    end
  end

  def cli(_) do
    IO.puts(:stderr, "usage: Valimc.Storage.Anvil.Import.cli([vanilla_world, valimc_world])")
    System.halt(2)
  end
end
