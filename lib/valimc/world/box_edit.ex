defmodule Valimc.World.BoxEdit do
  @moduledoc """
  Block edits of commands, all or nothing across region owners (VMC-077o):
  `/setblock`, `/fill`, `/clone` and `/place`.

  `read/3` reads a box from its owners (`Region.read_box/3`, one call per
  region, never generating an absent chunk). `commit/2` takes a plan by region:
  the edits, the states the plan was made from (`expected`) and the block
  entity records to write with them. Every owner first prepares its part: it
  checks the expected states still hold, that it can commit the edits and
  records, and locks the cells against other writes. Only when all prepared
  do they commit; otherwise every prepared part is released and nothing
  changes. A position in a region that is not running or in a chunk not
  generated yet is unloaded (`argument.pos.unloaded`), as vanilla's
  `getLoadedBlockPos` refuses it.

  A part may also carry `entities`, the records of entities its owner adopts
  in the same frame (an explosion's drops and primed TNT, VMC-050a), and
  `spill: true`, with which the containers it removes drop their contents
  instead of refusing (VMC-095). A command's part has `spill: :discard`, which
  leaves their contents behind, and may carry `data`, the compounds block
  entities are loaded from once the blocks are set, and `read`, the compounds
  its plan was made from (VMC-053q2). A `strict: true` part (`/fill … strict`)
  starts no updates around what it sets, a `strict: :known` one (a jigsaw's pieces)
  only what its blocks do as they are placed.

  A command's edit also has `steps`: its blocks set one after another in
  vanilla's order (`Valimc.World.BlockRules`' `:step` and `:settle`), in which
  blocks that lose their support meanwhile drop. The parts then only check and
  lock, and each group runs the steps of its sections in one rule run.

  The commits of several owners are separate durable frames: a crash between
  them can keep some (one frame per owner per tick and a shared log are
  VMC-077f's).
  """
  alias Valimc.Data.Grid
  alias Valimc.World
  alias Valimc.World.Region

  @retries 50
  # How long an edit waits for others that hold its cells or sections (ms).
  @waits 1_000

  @doc """
  The states of the box `{min, max}` in `dimension` as a `position => state`
  map, or `{:error, :unloaded}`.
  """
  def read(dimension, {x0, y0, z0}, {x1, y1, z1}) do
    parts =
      for {key, {{ax, _, az}, {bx, _, bz}}} <- split({x0, y0, z0}, {x1, y1, z1}),
          do: {key, {ax, y0, az}, {bx, y1, bz}}

    Enum.reduce_while(parts, {:ok, %{}}, fn {key, min, max}, {:ok, acc} ->
      with {:ok, owner} <-
             World.existing_owner(Grid.section(dimension, key, :section)),
           {:ok, states} <- Region.read_box(owner, min, max) do
        {:cont, {:ok, Map.merge(acc, Map.new(Enum.zip(positions(min, max), decode(states))))}}
      else
        _ -> {:halt, {:error, :unloaded}}
      end
    end)
  end

  @doc """
  Commit `parts` (`region key => %{edits, expected, entries, entities, spill}`, all
  but the edits optional) in `dimension`: `:ok`, `{:error, :unloaded}` or
  `{:error, reason}` with nothing changed.
  """
  def commit(dimension, parts), do: with({:ok, _loaded} <- load(dimension, parts), do: :ok)

  @doc """
  `commit/2` that returns `{:ok, positions}`: those whose compound the parts'
  data changed, and with `steps` those whose block a step changed.
  """
  def load(dimension, parts, steps \\ []) do
    token = :crypto.strong_rand_bytes(16)

    owners =
      Enum.reduce_while(Enum.sort(parts), {:ok, []}, fn {key, part}, {:ok, acc} ->
        case World.existing_owner(Grid.section(dimension, key, :section)) do
          {:ok, owner} -> {:cont, {:ok, [{key, owner, part} | acc]}}
          _ -> {:halt, {:error, :unloaded}}
        end
      end)

    with {:ok, owners} <- owners,
         owners = Enum.reverse(owners),
         :ok <- lock(owners, token, System.monotonic_time(:millisecond) + @waits) do
      if steps == [], do: commit_parts(owners, token), else: run(owners, token, steps, [])
    end
  end

  defp commit_parts(owners, token) do
    Enum.reduce(owners, {:ok, []}, fn {_, owner, part}, result ->
      entries = Map.get(part, :entries, %{})

      case {result, retrying(fn -> Region.commit_box(owner, token, entries) end)} do
        {{:ok, all}, {:ok, loaded}} when is_list(loaded) -> {:ok, loaded ++ all}
        {{:ok, _}, {:ok, _}} -> result
        {{:ok, _}, error} -> error
        _ -> result
      end
    end)
  end

  # The steps of the first owner's group, then of the groups of the others.
  defp run([], _token, _steps, changed), do: {:ok, changed}

  defp run([{_, owner, _} | rest] = owners, token, steps, changed) do
    with {:ok, keys, results, loaded} <-
           retrying(fn -> Region.run_box(owner, token, steps) end),
         {ran, left} = Enum.split_with(rest, fn {key, _, _} -> key in keys end),
         {:ok, more} <- load_parts(ran) do
      set = for {{:step, position, _, _, _, _}, 1} <- Enum.zip(steps, results), do: position
      steps = if left == [], do: [], else: Enum.reject(steps, &(region(elem(&1, 1)) in keys))
      run(left, token, steps, set ++ loaded ++ more ++ changed)
    else
      error ->
        for {_, owner, _} <- owners, do: Region.abort_box(owner, token)
        error
    end
  end

  defp load_parts(parts) do
    Enum.reduce_while(parts, {:ok, []}, fn {_, owner, part}, {:ok, all} ->
      edited = Map.keys(part.edits)

      case retrying(fn -> Region.load_box(owner, edited, Map.get(part, :data, %{})) end) do
        {:ok, loaded} -> {:cont, {:ok, loaded ++ all}}
        error -> {:halt, error}
      end
    end)
  end

  defp region({x, _, z}), do: Grid.region_key(Grid.chunk_key(x, z))

  # Nothing stays locked while it waits, so two edits never wait for each other.
  defp lock(owners, token, until) do
    with {:error, busy} when busy in [:box_edit_pending, :box_edits_busy] <-
           prepare(owners, token, []),
         true <- System.monotonic_time(:millisecond) < until or {:error, busy} do
      Process.sleep(10)
      lock(owners, token, until)
    end
  end

  defp prepare([], _token, _prepared), do: :ok

  defp prepare([{_, owner, part} | rest], token, prepared) do
    edits = part.edits
    expected = Map.get(part, :expected, %{})
    entries = Map.get(part, :entries, %{})
    entities = Map.get(part, :entities, [])

    spill = Map.get(part, :spill, false)
    data = {Map.get(part, :data, %{}), Map.get(part, :read, %{}), Map.get(part, :strict, false)}

    case Region.prepare_box(owner, token, edits, expected, entries, entities, spill, data) do
      :ok ->
        prepare(rest, token, [owner | prepared])

      error ->
        for owner <- prepared, do: Region.abort_box(owner, token)
        unloaded(error)
    end
  end

  defp retrying(call, retries \\ @retries) do
    case call.() do
      {:error, {:retry, :box_edit_busy}} when retries > 0 ->
        Process.sleep(5)
        retrying(call, retries - 1)

      result ->
        result
    end
  end

  defp unloaded({:error, {:retry, :chunk_generating}}), do: {:error, :unloaded}
  defp unloaded(error), do: error

  @doc """
  The compounds of the block entities at `positions` in `dimension`, without
  the positions that have none: `{:ok, %{position => tag}}` or `{:error, :unloaded}`.
  """
  def data(dimension, positions) do
    positions
    |> Enum.group_by(&region/1)
    |> Enum.reduce_while({:ok, %{}}, fn {key, positions}, {:ok, acc} ->
      with {:ok, owner} <- World.existing_owner(Grid.section(dimension, key, :section)),
           {:ok, data} <- Region.block_data(owner, positions) do
        {:cont, {:ok, Map.merge(acc, data)}}
      else
        _ -> {:halt, {:error, :unloaded}}
      end
    end)
  end

  @doc "Group `edits` (`position => state`) by region key."
  def by_region(edits) do
    Enum.group_by(edits, fn {position, _} -> region(position) end)
    |> Map.new(fn {key, cells} -> {key, Map.new(cells)} end)
  end

  # The box split by region: `{key, {min, max}}` (y as given).
  defp split({x0, y0, z0}, {x1, y1, z1}) do
    size = Grid.region_size() * 16

    for rx <- Integer.floor_div(x0, size)..Integer.floor_div(x1, size),
        rz <- Integer.floor_div(z0, size)..Integer.floor_div(z1, size) do
      {{rx, rz},
       {{max(x0, rx * size), y0, max(z0, rz * size)},
        {min(x1, rx * size + size - 1), y1, min(z1, rz * size + size - 1)}}}
    end
  end

  # Positions in `read_box` order: x fastest, then y, then z.
  defp positions({x0, y0, z0}, {x1, y1, z1}),
    do: for(z <- z0..z1, y <- y0..y1, x <- x0..x1, do: {x, y, z})

  defp decode(states), do: for(<<state::16 <- states>>, do: state)
end
