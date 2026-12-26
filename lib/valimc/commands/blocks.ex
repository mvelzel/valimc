defmodule Valimc.Commands.Blocks do
  @moduledoc """
  Area commands (VMC-053j): `clone` with the data of its block entities
  (VMC-053q2), `fillbiome` and `forceload` over `Valimc.World.ForcedChunks`.
  A clone is one box edit over its source and destination, all or nothing
  (`Valimc.World.BoxEdit`); into another dimension it is one edit in each.
  """
  alias Valimc.Data.Grid
  alias Valimc.Text.Error
  alias Valimc.Commands.{Feedback, Source, World}
  alias Valimc.Text
  alias Valimc.Blocks.BlockEntityTypes
  alias Valimc.Data.{BlockFacts, Blocks}
  alias Valimc.World.ForcedChunks

  # The source's dimension, as forceload messages name it.
  defp here(source), do: Valimc.World.Dimension.name(source.dimension)

  # ---- clone ----

  @doc "`/clone [from <dim>] <begin> <end> [to <dim>] <destination> [strict] [replace|masked|filtered <filter>] [force|move|normal]`."
  def clone(arguments, source) do
    from = dimension!(source, arguments["sourceDimension"])
    to = dimension!(source, arguments["targetDimension"])
    from_a = Source.block_loaded!(from, arguments["begin"])
    from_b = Source.block_loaded!(from, arguments["end"])
    destination = Source.block_loaded!(to, arguments["destination"])
    {min, max} = box(from_a, from_b)
    {dx, dy, dz} = sub(destination, min)
    {to_min, to_max} = {destination, add(max, {dx, dy, dz})}
    mode = Enum.find_value(arguments.literals, :normal, &mode/1)
    strict? = "strict" in arguments.literals
    strict = [strict: strict?]

    if mode == :normal and from.dimension == to.dimension and
         intersects?({min, max}, {to_min, to_max}),
       do: Error.fail!("commands.clone.overlap")

    area = volume(min, max)
    limit = Valimc.World.GameRules.get(:max_block_modifications)
    if area > limit, do: Error.fail!("commands.clone.toobig", [limit, {:long, area}])

    barrier = Blocks.default_state("barrier")
    air = Blocks.default_state("air")
    # Destinations above or below the world are skipped and not counted.
    {min_y, height} = Valimc.World.Dimension.bounds(to.dimension)
    to_min = put_elem(to_min, 1, max(elem(to_min, 1), min_y))
    to_max = put_elem(to_max, 1, min(elem(to_max, 1), min_y + height - 1))
    destinations = if elem(to_min, 1) <= elem(to_max, 1), do: [{to_min, to_max}], else: []

    # The cells the filter takes with the compounds of their block entities.
    chosen = fn current ->
      cells =
        for {{x, y, z} = position, state} <- current,
            x in elem(min, 0)..elem(max, 0) and y in elem(min, 1)..elem(max, 1) and
              z in elem(min, 2)..elem(max, 2),
            "masked" not in arguments.literals or
              Blocks.name(Blocks.block_id(state)) not in ~w(air cave_air void_air),
            do: position

      cells = World.matching(from, arguments["filter"], cells, current)

      data =
        World.block_data!(
          from,
          Enum.filter(cells, &(BlockEntityTypes.type_id(current[&1]) != nil))
        )

      {Map.new(cells, &{&1, current[&1]}), data}
    end

    # The edit that puts them at their destinations and clears `cleared`, after
    # the steps `clearing` does that by.
    place = fn {entries, data}, cleared, clearing, read, current ->
      placed =
        for {position, state} <- entries,
            {_, y, _} = destination = add(position, {dx, dy, dz}),
            y >= min_y and y < min_y + height,
            into: %{},
            do: {destination, state}

      count = Enum.count(placed, fn {_, state} -> state != barrier end)
      if count == 0, do: Error.fail!("commands.clone.failed")

      edits =
        for {position, state} <- Map.merge(cleared, placed),
            current[position] != state,
            into: %{},
            do: {position, state}

      data =
        for {position, tag} <- data,
            destination = add(position, {dx, dy, dz}),
            is_map_key(placed, destination),
            into: %{},
            do: {destination, tag}

      steps = if strict?, do: [], else: clearing ++ placing(entries, placed, {dx, dy, dz})
      {edits, %{data: data, read: read, steps: steps}, fn _ -> count end}
    end

    clear = fn {entries, _} -> Map.new(entries, fn {position, _} -> {position, air} end) end
    clearing = fn {entries, _} -> if strict?, do: [], else: clearing(entries) end

    count =
      if from.dimension == to.dimension do
        # One box edit over the source and destination.
        World.edit!(
          from,
          [{min, max} | destinations],
          fn current ->
            {_, data} = chosen = chosen.(current)

            if mode == :move,
              do: place.(chosen, clear.(chosen), clearing.(chosen), data, current),
              else: place.(chosen, %{}, [], data, current)
          end,
          strict
        )
      else
        # One in each dimension: the destination first, so nothing is lost.
        {:ok, current} = World.read!(from, {min, max})
        {_, data} = chosen = chosen.(current)
        count = World.edit!(to, destinations, &place.(chosen, %{}, [], %{}, &1), strict)

        if mode == :move do
          World.edit!(
            from,
            [{min, max}],
            fn current ->
              {Map.reject(clear.(chosen), fn {position, state} -> current[position] == state end),
               %{data: %{}, read: data, steps: clearing.(chosen)}, fn _ -> count end}
            end,
            strict
          )
        end

        count
      end

    Feedback.success(source, Text.translatable("commands.clone.success", [count]))
    count
  end

  # `CloneCommands.clone` sorts the blocks: solid ones first, then those with a
  # block entity, then the others, which may stand on them.
  defp sorted(entries) do
    kinds =
      entries
      |> Enum.sort_by(fn {{x, y, z}, _} -> {z, y, x} end)
      |> Enum.group_by(fn {_, state} ->
        cond do
          BlockEntityTypes.type_id(state) != nil -> :entities
          BlockFacts.flag?(state, :solid_render) -> :solid
          BlockFacts.flag?(state, :full_collision) -> :solid
          true -> :others
        end
      end)

    for kind <- [:solid, :entities, :others], do: Map.get(kinds, kind, [])
  end

  # What moved is cleared behind barriers, so that nothing in it falls apart;
  # the blocks beside it hear of the air.
  defp clearing(entries) do
    [_, _, others] = sorted(entries)
    loose = MapSet.new(others, &elem(&1, 0))

    {last, first} =
      entries
      |> Map.keys()
      |> Enum.sort_by(fn {x, y, z} -> {z, y, x} end)
      |> Enum.split_with(&(not MapSet.member?(loose, &1)))

    cells = Enum.reverse(first) ++ last
    [barrier, air] = for name <- ~w(barrier air), do: Blocks.default_state(name)

    for(cell <- cells, do: {:step, cell, barrier, entries[cell], 0, [:silent]}) ++
      for cell <- cells, do: {:step, cell, air, barrier, 0, [:updates]}
  end

  # The blocks at their destinations, in place of barriers.
  defp placing(entries, placed, offset) do
    [solid, entities, others] =
      for kind <- sorted(entries) do
        for {position, state} <- kind,
            destination = add(position, offset),
            is_map_key(placed, destination),
            do: {destination, state}
      end

    blocks = solid ++ entities ++ others
    reverse = Enum.reverse(blocks)
    barrier = Blocks.default_state("barrier")

    for({cell, state} <- reverse, do: {:step, cell, barrier, state, 0, [:silent]}) ++
      for({cell, state} <- blocks ++ entities, do: {:step, cell, state, barrier, 0, []}) ++
      for {cell, _} <- reverse, do: {:settle, cell, true}
  end

  defp mode("force"), do: :force
  defp mode("move"), do: :move
  defp mode(_), do: nil

  # The source in the dimension `from` or `to` names, or its own.
  defp dimension!(source, nil), do: source

  defp dimension!(source, id) do
    case Valimc.World.Dimension.parse(id) do
      {:ok, dimension} -> %{source | dimension: dimension}
      :error -> Error.fail!("argument.dimension.invalid", [id])
    end
  end

  defp box({ax, ay, az}, {bx, by, bz}),
    do: {{min(ax, bx), min(ay, by), min(az, bz)}, {max(ax, bx), max(ay, by), max(az, bz)}}

  defp add({a, b, c}, {x, y, z}), do: {a + x, b + y, c + z}
  defp sub({a, b, c}, {x, y, z}), do: {a - x, b - y, c - z}
  defp volume({ax, ay, az}, {bx, by, bz}), do: (bx - ax + 1) * (by - ay + 1) * (bz - az + 1)

  defp intersects?({{a0, b0, c0}, {a1, b1, c1}}, {{x0, y0, z0}, {x1, y1, z1}}),
    do: a0 <= x1 and x0 <= a1 and b0 <= y1 and y0 <= b1 and c0 <= z1 and z0 <= c1

  # ---- fillbiome ----

  @doc "`/fillbiome <from> <to> <biome> [replace <filter>]` (VMC-053j4)."
  def fillbiome(%{"from" => from, "to" => to, "biome" => biome} = arguments, source) do
    {ax, ay, az} = Source.block_in_world!(source, from)
    {bx, by, bz} = Source.block_in_world!(source, to)
    # `quantize`: down to the corner of the biome cell.
    q = fn v -> Bitwise.band(v, -4) end
    min = {q.(min(ax, bx)), q.(min(ay, by)), q.(min(az, bz))}
    max = {q.(max(ax, bx)), q.(max(ay, by)), q.(max(az, bz))}
    {x0, y0, z0} = min
    {x1, y1, z1} = max
    volume = (x1 - x0 + 1) * (y1 - y0 + 1) * (z1 - z0 + 1)
    limit = Valimc.World.GameRules.get(:max_block_modifications)
    if volume > limit, do: Error.fail!("commands.fillbiome.toobig", [limit, {:long, volume}])

    id = fn name -> Valimc.Protocol.Data.registry_id("minecraft:worldgen/biome", name) end

    filter =
      case arguments["filter"] do
        nil -> nil
        {:resource, name} -> [id.(name)]
        {:tag, _, members} -> members
      end

    chunks =
      for cz <- Integer.floor_div(z0, 16)..Integer.floor_div(z1, 16),
          cx <- Integer.floor_div(x0, 16)..Integer.floor_div(x1, 16),
          do: {cx, cz}

    count =
      chunks
      |> Enum.group_by(&Grid.region_key/1)
      |> Enum.reduce(0, fn {key, group}, count ->
        with {:ok, owner} <- Source.owner(source, key),
             {:ok, changed} <-
               Valimc.World.Region.fill_biomes(owner, group, {min, max}, id.(biome), filter) do
          count + changed
        else
          {:error, {:retry, :chunk_generating}} -> Error.fail!("argument.pos.unloaded")
          _ -> Error.fail!("argument.pos.unloaded")
        end
      end)

    if count == 0, do: Error.fail!("commands.fillbiome.no_changes")

    Feedback.success(
      source,
      Text.translatable("commands.fillbiome.success.count", [count, x0, y0, z0, x1, y1, z1])
    )

    count
  end

  # ---- forceload ----

  defp column(source, coordinates) do
    {x, _, z} = Source.block_pos(source, coordinates)
    {x, z}
  end

  defp chunk_text({x, z}), do: "[#{x}, #{z}]"

  @doc "`/forceload add|remove <from> [<to>]`, `remove all` and `query [<pos>]`."
  def forceload(%{literals: literals} = arguments, source) do
    case {literals, arguments} do
      {["add"], _} -> change(arguments, source, :add)
      {["remove"], _} -> change(arguments, source, :remove)
      {["remove", "all"], _} -> forceload_remove_all(source)
      {["query"], %{"pos" => pos}} -> forceload_query_pos(pos, source)
      {["query"], _} -> forceload_query(source)
    end
  end

  defp change(arguments, source, operation) do
    {ax, az} = column(source, arguments["from"])
    {bx, bz} = if arguments["to"], do: column(source, arguments["to"]), else: {ax, az}
    {min_x, max_x} = Enum.min_max([ax, bx])
    {min_z, max_z} = Enum.min_max([az, bz])

    if Enum.any?([min_x, max_x, min_z, max_z], &(&1 < -30_000_000 or &1 >= 30_000_000)),
      do: Error.fail!("argument.pos.outofworld")

    {cx0, cx1, cz0, cz1} =
      {div_floor(min_x), div_floor(max_x), div_floor(min_z), div_floor(max_z)}

    count = (cx1 - cx0 + 1) * (cz1 - cz0 + 1)
    if count > 256, do: Error.fail!("commands.forceload.toobig", [256, {:long, count}])

    chunks = for(x <- cx0..cx1, z <- cz0..cz1, do: {x, z})
    changed = ForcedChunks.change(operation, chunks, source.dimension)

    key = if operation == :add, do: "added", else: "removed"

    case changed do
      [] ->
        Error.fail!("commands.forceload.#{key}.failure")

      [chunk] ->
        Feedback.success(
          source,
          Text.translatable("commands.forceload.#{key}.single", [chunk_text(chunk), here(source)])
        )

      many ->
        Feedback.success(
          source,
          Text.translatable("commands.forceload.#{key}.multiple", [
            length(many),
            here(source),
            chunk_text({cx0, cz0}),
            chunk_text({cx1, cz1})
          ])
        )
    end

    length(changed)
  end

  defp div_floor(block), do: Integer.floor_div(block, 16)

  defp forceload_remove_all(source) do
    ForcedChunks.remove_all(source.dimension)
    Feedback.success(source, Text.translatable("commands.forceload.removed.all", [here(source)]))
    0
  end

  defp forceload_query_pos(pos, source) do
    {x, z} = column(source, pos)
    chunk = {div_floor(x), div_floor(z)}

    if chunk in ForcedChunks.all(source.dimension) do
      Feedback.success(
        source,
        Text.translatable("commands.forceload.query.success", [chunk_text(chunk), here(source)]),
        false
      )

      1
    else
      Error.fail!("commands.forceload.query.failure", [chunk_text(chunk), here(source)])
    end
  end

  defp forceload_query(source) do
    # Sorted as the packed chunk long: z, then x as an unsigned 32-bit value.
    chunks =
      Enum.sort_by(ForcedChunks.all(source.dimension), fn {x, z} ->
        {z, Bitwise.band(x, 0xFFFFFFFF)}
      end)

    list = Enum.map_join(chunks, ", ", &chunk_text/1)

    case chunks do
      [] ->
        Feedback.failure(
          source,
          Text.translatable("commands.forceload.added.none", [here(source)])
        )

      [_] ->
        Feedback.success(
          source,
          Text.translatable("commands.forceload.list.single", [here(source), list]),
          false
        )

      many ->
        Feedback.success(
          source,
          Text.translatable("commands.forceload.list.multiple", [length(many), here(source), list]),
          false
        )
    end

    length(chunks)
  end
end
