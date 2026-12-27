defmodule Valimc.World do
  @moduledoc """
  Section ownership and spatial topics. There is no global world mutation
  process: each section belongs to one group process (VMC-077j), found
  through the Directory's routes by its dimension-explicit key
  (`Grid.section/2`); routing never reads the calling process's
  context.
  """
  alias Valimc.Data.Grid
  alias Valimc.World.{BlockSnapshot, Directory}

  def region({_, _, _} = key) do
    Valimc.World.Owners.ensure(
      # A dead owner's row is the Directory's to replace: admit at once.
      fn ->
        case Directory.lookup(key) do
          {pid, _, _} -> if Process.alive?(pid), do: pid
          nil -> nil
        end
      end,
      fn ->
        case Directory.admit(key) do
          {:error, {:retry, :region_restarting}} -> :retry
          result -> result
        end
      end,
      {:retry, :region_restarting}
    )
  end

  # A group that retired as the call reached it (its section moved): ask again.
  def chunk(dimension, key) do
    with {:ok, pid} <- region(Grid.section(dimension, key)),
         do: GenServer.call(pid, {:chunk, key}, 15_000)
  catch
    :exit, {reason, _} when reason in [:normal, :noproc] -> chunk(dimension, key)
  end

  @doc """
  A section's publication as a streaming connection reads it, without asking
  its owner (VMC-077e, VMC-081k): `{pid, table, generated}`, where `generated`
  (`BlockSnapshot.generated/1`) changes whenever chunks of the section become
  generated; nil while the section loads (vanilla sends only loaded chunks). A
  section not running is started, unless `start` is false.
  """
  def stream_source({_, _, _} = section, start \\ true) do
    with {pid, table} <- route(section, start),
         count when is_integer(count) <- BlockSnapshot.generated(table) do
      {pid, table, count}
    else
      _ -> nil
    end
  end

  @doc "The generated ones of `chunks` in a section's publication `table` (none once it is gone)."
  def generated(table, chunks), do: Enum.reject(chunks, &BlockSnapshot.absent?(table, &1))

  @doc """
  How a generated chunk of the section owned by `pid`, publishing in `table`, is
  sent: `{:frame, frame}` when its owner published the chunk's packet next to
  its snapshot, `{:owner, pid}` when it must be requested (`request_chunk/2`).
  """
  def chunk_source(table, key, pid) do
    case :ets.lookup(table, {:frame, key}) do
      [{_, frame}] -> {:frame, frame}
      [] -> {:owner, pid}
    end
  rescue
    # The owner's table went with it after the lookup; its request fails too.
    ArgumentError -> {:owner, pid}
  end

  defp route(region, start) do
    case Directory.lookup(region) do
      {pid, _, %{publication: table}} ->
        {pid, table}

      {_, _, _} ->
        nil

      nil ->
        if start, do: region(region)
        nil
    end
  end

  @doc """
  Ask `owner` for `key`'s chunk packet without waiting (VMC-077e): the reply
  (`{:reply, frame}` or an error) arrives as a message for
  `:gen_server.check_response/3` under the returned request id.
  """
  def request_chunk(owner, key), do: :gen_server.send_request(owner, {:chunk, key})

  @doc "The block at `position` (a state id) or `{:error, reason}`."
  def item_owner({_, _, _} = key), do: owner(key)

  @doc "Find an existing incarnation without loading or starting a region."
  def existing_owner({_, _, _} = key) do
    case Directory.lookup(key) do
      {pid, _, %{epoch: epoch}} ->
        if Process.alive?(pid),
          do: {:ok, {pid, epoch}},
          else: Valimc.Data.Error.retry(:region_unavailable)

      _ ->
        Valimc.Data.Error.retry(:region_unavailable)
    end
  end

  def owner({_, _, _} = key) do
    with {:ok, pid} <- region(key) do
      case Directory.lookup(key) do
        {^pid, _, %{epoch: epoch}} ->
          {:ok, {pid, epoch}}

        {^pid, _, :loading} ->
          {_, plain} = Grid.split_section(key)
          GenServer.call(pid, {:owner, plain}, 5000 * Valimc.config(:owner_call_scale, pid))

        # Handed to another group meanwhile (VMC-077j): the section is the same.
        {other, _, %{epoch: epoch}} ->
          if Process.alive?(other),
            do: {:ok, {other, epoch}},
            else: Valimc.Data.Error.retry(:region_restarting)

        _ ->
          Valimc.Data.Error.retry(:region_restarting)
      end
    else
      {:error, _} = error -> error
    end
  catch
    # The owner died or overran while finishing its load.
    :exit, {_reason, {GenServer, :call, _}} -> Valimc.Data.Error.retry(:region_restarting)
  end

  # Publication reads never allocate regions, enqueue messages or confer authority.
  def item_snapshot({_, _, _} = key) do
    case Directory.lookup(key) do
      {_, _, %{publication: table}} ->
        Valimc.Entity.Publication.source(table, :items)

      _ ->
        %{}
    end
  rescue
    # The region/table may have died after registry lookup.
    ArgumentError -> %{}
  end

  @doc "The published views of the items of the section `key`, none while it is not loaded."
  def items({_, _, _} = key) do
    case Directory.lookup(key) do
      {_, _, %{publication: table}} -> Valimc.Entity.Publication.items(table)
      _ -> []
    end
  rescue
    ArgumentError -> []
  end

  @doc "Public lid presentation for a loaded chunk; never contains storage contents."
  def chest_lid_snapshot(dimension, chunk) do
    case Directory.lookup(Grid.section(dimension, chunk)) do
      {pid, _, %{epoch: epoch, publication: table}} ->
        case :ets.lookup(table, {:container_lids, chunk}) do
          [{{:container_lids, ^chunk}, ^epoch, positions, frame}] ->
            if Process.alive?(pid), do: {:ok, {pid, epoch}, positions, frame}, else: :empty

          _ ->
            :empty
        end

      _ ->
        :empty
    end
  rescue
    ArgumentError -> :empty
  end

  @doc """
  The entity views (every kind) an observer may see: at most 64 sections (by
  key, of one dimension) and `EntityReplication.max_visible/0` views, in chunk
  order. `cache` retains section revisions and populated chunk rows; unchanged
  sections reuse their views, including empty ones. Returns `{views, cache}`.
  """
  def visible_entities(regions, chunks, cache \\ %{}),
    do: Valimc.World.EntityViews.read(regions, chunks, cache)

  @doc """
  The published views in `chunks` of `dimension` that a player's touch can
  take (`Valimc.Entity.Publication.touches/2`), by id.
  """
  def touches(dimension, chunks) do
    # Every player asks this every tick: chunks of one section share its look-up.
    {_, _, touched} =
      Enum.reduce(chunks, {nil, nil, %{}}, fn chunk, {section, table, acc} ->
        {section, table} =
          case Grid.region_key(chunk) do
            ^section -> {section, table}
            other -> {other, publication(dimension, other)}
          end

        views = if table, do: Valimc.Entity.Publication.touches(table, chunk), else: %{}

        cond do
          views == %{} -> {section, table, acc}
          acc == %{} -> {section, table, views}
          true -> {section, table, Map.merge(acc, views, &Valimc.World.EntityViews.newer/3)}
        end
      end)

    touched
  end

  defp publication(dimension, section) do
    case Directory.lookup(Grid.section(dimension, section, :section)) do
      {_, _, %{publication: table}} -> table
      _ -> nil
    end
  end

  @doc """
  The entity frames of section `key` after tick `last`
  (`Valimc.Entity.Publication.frames/2`); none while it is not loaded.
  """
  def entity_frames({_, _, _} = key, last) do
    case Directory.lookup(key) do
      {_, _, %{publication: table}} -> Valimc.Entity.Publication.frames(table, last)
      _ -> {:ok, last || 0, []}
    end
  rescue
    ArgumentError -> {:ok, last || 0, []}
  end

  @doc """
  The bodies (mobs and other non-item entities, VMC-043a) the loaded sections
  own, as `[{section key, view}]`: of `dimension`, or of every dimension
  (nil). Read from published views, without asking an owner.
  """
  def bodies(dimension \\ nil), do: entities(dimension, [:mob, :object])

  @doc """
  `bodies/1` with dropped items and experience orbs (VMC-043a1): every entity
  but players, the entities a selector picks beside them.
  """
  def entities(dimension \\ nil, kinds \\ [:mob, :object, :item, :orb]) do
    for {{dim, _, _} = key, _pid, _token, _monitor, %{publication: table}} <-
          :ets.tab2list(Valimc.RegionRoutes),
        dimension == nil or dim == dimension,
        {_, %{kind: kind} = view} <- safe_source(table),
        kind in kinds,
        do: {key, view}
  rescue
    ArgumentError -> []
  end

  @doc "The published views of the entities of the section `key`, none while it is not loaded."
  def section_entities({_, _, _} = key) do
    case Directory.lookup(key) do
      {_, _, %{publication: table}} -> Map.values(safe_source(table))
      _ -> []
    end
  end

  defp safe_source(table) do
    Valimc.Entity.Publication.source(table, :items)
  rescue
    ArgumentError -> %{}
  end

  def visible_items(regions, chunks), do: visible_kind(regions, chunks, :item)

  defp visible_kind(regions, chunks, kind) do
    {views, _} = visible_entities(regions, chunks)
    for {id, %{kind: ^kind} = view} <- views, into: %{}, do: {id, view}
  end

  # Topics are section keys (VMC-026b, VMC-077j).
  @doc """
  `ServerLevel.globalLevelEvent` (an end portal opening, the dragon's death)
  from the section `key`: with the `global_sound_events` game rule every
  player hears it (VMC-006d), else it is a level event for the players near
  it.
  """
  def global_level_event({dimension, _, _} = key, type, position, data) do
    if Valimc.World.GameRules.get(:global_sound_events),
      do:
        Valimc.Player.PlayerList.broadcast({:global_level_event, type, position, data, dimension}),
      else: publish(key, {:level_events, [{position, type, data}]})
  end

  def publish({dimension, _, _} = key, event) do
    # Events of the Nether and the End name their dimension (VMC-026b), so a
    # player that just left it drops them; the overworld's stay as they were.
    event = if dimension == :overworld, do: event, else: {:in_dimension, dimension, event}

    Valimc.World.Outbox.publish(key, event)
  end

  def subscribe(keys, previous) do
    for key <- MapSet.difference(previous, keys),
        do: Registry.unregister(Valimc.VisibilityRegistry, topic!(key))

    for key <- MapSet.difference(keys, previous),
        do: Registry.register(Valimc.VisibilityRegistry, topic!(key), nil)

    keys
  end

  defp topic!({dimension, sx, sz} = key)
       when is_atom(dimension) and is_integer(sx) and is_integer(sz),
       do: key
end
