defmodule Valimc.World.SpawnInputs do
  @moduledoc """
  Natural spawning's resident inputs (VMC-081g2): what each section of a
  group keeps in the group's `MobWorld` for the spawn kernel
  (`Native.mob_world_spawn_set/2`), pushed only where its source changed.

  Per section: its Region resource and native mob section, its simulated
  and absent chunks as masks, the rows and boxes of its own (Elixir) mobs
  and of its other living bodies, its spawner blocks with their saved
  configuration and its kept starts of structures that override spawns. A
  source is compared by identity with the one last pushed, so a section
  whose terms did not change costs a few comparisons; one whose entries
  changed recomputes its rows and pushes them only when they differ.
  """
  alias Valimc.Data.EntityTypes
  alias Valimc.Entity.NativeMobs

  @spawner Valimc.Blocks.BlockEntityTypes.type_named("minecraft:mob_spawner")

  @doc """
  Pushes into `world` what changed in `sections` (`%{key => resource}`)
  since `seen` (what the last sync pushed, nil at first) and drops the
  sections that left; without a `seen` of this world, every section is
  pushed whole and the world keeps no other. Returns the new `seen` and how
  many chunks the sections simulate.
  """
  def sync(world, sections, seen) do
    {reset, seen} =
      case seen do
        %{world: ^world, sections: kept} -> {false, kept}
        _ -> {true, %{}}
      end

    {changes, now, simulated} =
      Enum.reduce(sections, {[], %{}, 0}, fn {key, resource}, {changes, now, n} ->
        {change, kept} = section(key, resource, Map.get(seen, key, %{}))
        changes = if change == %{}, do: changes, else: [{key, change} | changes]
        {changes, Map.put(now, key, kept), n + MapSet.size(resource.tickets.simulated)}
      end)

    changes =
      for(key <- Map.keys(seen), not Map.has_key?(sections, key), do: {key, :drop}) ++ changes

    if reset or changes != [],
      do: :ok = Valimc.Native.mob_world_spawn_set(world, reset, changes)

    {%{world: world, sections: now}, simulated}
  end

  defp section(key, resource, seen) do
    store = resource.entities.store

    ids =
      {resource.blocks.ref, store.entries, resource.tickets.simulated, resource.generation.absent,
       resource.block_entities.entries, resource.structures, native(store)}

    # A section none of whose sources changed costs this comparison.
    case seen do
      %{ids: ^ids} -> {%{}, seen}
      _ -> section(key, resource, seen, ids)
    end
  end

  defp section(key, resource, seen, ids) do
    store = resource.entities.store
    simulated = resource.tickets.simulated
    absent = resource.generation.absent
    entries = store.entries
    block_entities = resource.block_entities.entries

    kept = %{
      ids: ids,
      region: resource.blocks.ref,
      native: native(store),
      simulated: simulated,
      absent: absent,
      entries: entries,
      block_entities: block_entities,
      structures: resource.structures
    }

    change =
      %{}
      |> changed(:region, kept.region, seen, & &1)
      |> changed(:native, kept.native, seen, & &1)
      |> changed(:simulated, simulated, seen, &NativeMobs.simulated_mask(key, &1))
      |> changed(:absent, absent, seen, &NativeMobs.simulated_mask(key, &1))
      |> changed(:structures, kept.structures, seen, &Map.to_list/1)

    # The owner's mobs and bodies: their rows depend on the entries and on
    # which chunks simulate.
    {change, kept} =
      if same?(seen, :entries, entries) and same?(seen, :simulated, simulated) do
        {change, Map.put(kept, :rows, seen.rows)}
      else
        rows = bodies(entries)

        if Map.get(seen, :rows) == rows,
          do: {change, Map.put(kept, :rows, rows)},
          else: {Map.put(change, :bodies, rows), Map.put(kept, :rows, rows)}
      end

    # The spawner blocks, parsed once per compound.
    if same?(seen, :block_entities, block_entities) do
      {change, Map.put(kept, :spawners, seen.spawners)}
    else
      parsed = Map.get(seen, :spawners, {[], %{}})
      spawners = spawners(block_entities, elem(parsed, 1))

      if elem(spawners, 0) == elem(parsed, 0),
        do: {change, Map.put(kept, :spawners, spawners)},
        else: {Map.put(change, :spawners, elem(spawners, 0)), Map.put(kept, :spawners, spawners)}
    end
  end

  defp same?(seen, field, value), do: Map.has_key?(seen, field) and Map.get(seen, field) === value

  defp changed(change, field, value, seen, push) do
    if same?(seen, field, value), do: change, else: Map.put(change, field, push.(value))
  end

  defp native(%{native: %{ref: ref}}), do: ref
  defp native(_store), do: nil

  @doc """
  The boxes of a section's bodies that are not mobs (a mob's section's
  census counts it, VMC-081d).
  """
  def bodies(entries),
    do: for({_, %{kind: :object, entity: e, body: %{type: type}}} <- entries, do: box(type, e))

  defp box(type, %{x: x, y: y, z: z}) do
    %{width: w, height: h} = EntityTypes.fetch(type)
    {x - w / 2, y, z - w / 2, x + w / 2, y + h, z + w / 2}
  end

  # A section's spawner blocks as the kernel keeps them, by position, with
  # the compounds already parsed (`position => {nbt, pushed}`).
  defp spawners(block_entities, parsed) do
    {list, cache} =
      for {position, %{type: @spawner, nbt: nbt}} <- block_entities,
          reduce: {[], %{}} do
        {list, cache} ->
          entry =
            case parsed do
              %{^position => {^nbt, _} = entry} -> entry
              _ -> {nbt, spawner(position, nbt)}
            end

          case entry do
            {_, nil} -> {list, cache}
            {_, pushed} -> {[pushed | list], Map.put(cache, position, entry)}
          end
      end

    {Enum.sort_by(list, & &1.position), cache}
  end

  # `BaseSpawner.load` of the parts the kernel models: the type its spawn
  # data names (if ValiMC knows it), its delays, count and ranges; `stamp`
  # tells one compound from another, whose countdown starts anew (an egg
  # changes the mob only and leaves the countdown running).
  defp spawner(position, nbt) do
    case Valimc.Data.NBT.read(nbt) do
      {:ok, {:compound, fields}} ->
        short = fn name, default ->
          case fields[name] do
            {type, v} when type in [:short, :int] -> v
            _ -> default
          end
        end

        %{
          position: position,
          stamp: :erlang.phash2(Map.delete(fields, "SpawnData")),
          delay: short.("Delay", 20),
          kind: kind(fields["SpawnData"]),
          min_delay: short.("MinSpawnDelay", 200),
          max_delay: short.("MaxSpawnDelay", 800),
          count: short.("SpawnCount", 4),
          max_nearby: short.("MaxNearbyEntities", 6),
          player_range: short.("RequiredPlayerRange", 16),
          spawn_range: short.("SpawnRange", 4)
        }

      _ ->
        nil
    end
  end

  @doc """
  The spawner minecarts of `sections` in chunks that simulate (VMC-046b3), as
  the kernel's request takes them: `[{section key, id, spawner}]`, each with
  its body's countdown.
  """
  def carts(sections) do
    for {key, %{entities: %{store: store}} = resource} <- sections,
        map_size(store.spatial.vehicles) > 0,
        id <- Valimc.Entity.Spatial.vehicles(store.spatial),
        %{entity: %{x: x, y: y, z: z}, body: %{data: %{spawn_range: _} = data}} <-
          [store.entries[id]],
        MapSet.member?(resource.tickets.simulated, Valimc.Data.Grid.chunk_key(x, z)) do
      spawner =
        data
        |> Map.take(~w(delay min_delay max_delay count max_nearby player_range spawn_range)a)
        |> Map.merge(%{
          position: {floor(x), floor(y), floor(z)},
          stamp: 0,
          kind: kind(data.spawn_data || potential(data.potentials))
        })

      {key, id, spawner}
    end
  end

  # `getOrCreateNextSpawnData` of one without: its only potential.
  defp potential(potentials) do
    case Valimc.Data.NBT.items(potentials) do
      [{:compound, %{"data" => data}} | _] -> data
      _ -> nil
    end
  end

  defp kind({:compound, %{"entity" => {:compound, %{"id" => {:string, id}}}}}) do
    if EntityTypes.fetch(id), do: EntityTypes.id(id)
  end

  defp kind(_data), do: nil
end
