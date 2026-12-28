defmodule Valimc.Entity.Publication do
  @moduledoc """
  One published entity table per region for every entity kind (VMC-067,
  VMC-077h).

  What observers read of an entity is a row of its own, `{{:entity, id}, tick,
  view}`, written when it changed, with the tick its tracker last ran.
  `{{:entities, chunk}, {epoch, revision}, ids}` rows name what a chunk holds,
  with a fresh revision whenever something in it changed: observers read the
  small stamp first, and the views only of what they need.

  A chunk's still entities (`Body.still?/1`, VMC-051c) have a row of their
  own beside it, under `{cx, cz, :still}`: a mob walking past a wall of item
  frames does not write or read them again.

  `{:sights, chunk}` rows say in a few numbers an entity what decides who
  observes it (`sights/1`), in one binary: every connection near reads them
  each time something in the chunk moved (VMC-057b).

  Each tick's frame, the packets the owner's trackers encoded once as frame
  entries (`Valimc.Entity.Tracking`), goes into a ring of the last #{64}
  ticks (`{{:frame, slot}, tick, frame}`), and `{:frame_tick, tick}` names
  the newest.
  An observer forwards, for each entity it tracks, the packets of the frames
  after the view it spawned from; one that fell behind the ring resyncs.

  `{{:sheet, chunk}, tick, sheet, sights}` rows hold where the chunk's native
  mobs are and what an observer spawns each with (`Valimc.Entity.Sheet`) and
  their sights. Their other rows are written only when something other than
  their motion changed, and are read over their sheet.

  Compact `{:colliders, chunk}` rows hold only solid entity boxes and their
  handoff generations. Their stamps change with the boxes, so stationary
  player physics can invalidate a cached fit when a shulker's lid animates.

  `{:touches, chunk}` rows hold the views a player's touch can take: items,
  orbs, and arrows and tridents that may be picked up. Most chunks have none,
  and each player looks at nine every tick (VMC-057b).

  The table also keeps the owner's full views, one row per entity rewritten
  when it changes (`{{:entity_source, id}, view}`: what cross-region merge
  discovery and selectors read), and an index of the chunks with rows
  (`:entity_index`).
  """

  alias Valimc.Entity.{NativeBody, Observer, Sheet}

  @ring 64

  def ring, do: @ring

  @doc "An empty publication of incarnation `epoch`: no rows, revision 0."
  def init(table, epoch) do
    :ets.insert(table, [{:entity_index, %{}, 0}, {:entity_revision, {epoch, 0}}])
    :ok
  end

  @doc """
  Publish a tracking pass (`Valimc.Entity.Tracking.pass/6`) as of tick
  `tick`: the views that changed (nil for one gone), the chunks where one did
  with all they hold (one that holds nothing retires), the changed
  sources (one row per entity, `{{:entity_source, id}, view}`), the changed
  sheets (`[{chunk, sheet, sights}]`, both empty for a chunk that holds no
  native mob now) and its frame
  (a binary of frame entries; an empty one is not written).
  """
  def publish(table, epoch, tick, publication) do
    %{views: views, rows: rows, sources: sources, sheets: sheets, frame: frame} = publication

    # One write for all that is there, and no reader sees half of it.
    written =
      Enum.reduce(sheets, [], fn
        {chunk, <<>>, _}, written -> gone(table, {:sheet, chunk}, written)
        {chunk, sheet, sights}, written -> [{{:sheet, chunk}, tick, sheet, sights} | written]
      end)

    written =
      Enum.reduce(views, written, fn
        {id, nil}, written -> gone(table, {:entity, id}, written)
        {id, view}, written -> [{{:entity, id}, tick, view} | written]
      end)

    written =
      Enum.reduce(sources, written, fn
        {id, nil}, written -> gone(table, {:entity_source, id}, written)
        {id, view}, written -> [{{:entity_source, id}, view} | written]
      end)

    written =
      if rows != %{} or sheets != [],
        do: indexed(table, epoch, rows, sheets, written),
        else: written

    written =
      if frame == <<>>,
        do: written,
        else: [{{:frame, rem(tick, @ring)}, tick, frame}, {:frame_tick, tick} | written]

    if written != [], do: :ets.insert(table, written)
    :ok
  end

  defp gone(table, key, written) do
    :ets.delete(table, key)
    written
  end

  # The chunks' rows and the index of them.
  defp indexed(table, epoch, rows, sheets, written) do
    [{:entity_index, index, revision}] = :ets.lookup(table, :entity_index)

    {index, revision, written} =
      Enum.reduce(rows, {index, revision, written}, fn
        {chunk, row}, {index, revision, written} when row == %{} ->
          :ets.delete(table, {:entities, chunk})
          :ets.delete(table, {:sights, chunk})
          :ets.delete(table, {:colliders, chunk})
          :ets.delete(table, {:touches, chunk})
          {Map.delete(index, chunk), revision + 1, written}

        {chunk, row}, {index, revision, written} ->
          stamp = {epoch, revision + 1}
          {ids, sights, touches, colliders} = survey(:maps.to_list(row), <<>>, [], [], [])
          publish_colliders(table, {:colliders, chunk}, stamp, colliders)
          publish_touches(table, {:touches, chunk}, touches)
          written = [{{:entities, chunk}, stamp, ids}, {{:sights, chunk}, sights} | written]
          {Map.put(index, chunk, revision + 1), revision + 1, written}
      end)

    # Chunks where native mobs only moved.
    {index, revision} =
      Enum.reduce(sheets, {index, revision}, fn {chunk, _, _}, {index, revision} = acc ->
        if is_map_key(index, chunk) and not is_map_key(rows, chunk),
          do: {%{index | chunk => revision + 1}, revision + 1},
          else: acc
      end)

    # An unchanged section needs no chunk lookups.
    [{:entity_index, index, revision}, {:entity_revision, {epoch, revision}} | written]
  end

  @doc "Section incarnation and publication revision; empty chunks need no rows."
  def revision(table), do: :ets.lookup_element(table, :entity_revision, 2, nil)

  @doc "The chunks with rows and the revision of each."
  def index(table), do: :ets.lookup_element(table, :entity_index, 2, %{})

  @doc "The views in `chunk`, by id."
  def views(table, chunk) do
    views(table, chunk, :ets.lookup_element(table, {:entities, chunk}, 3, []))
  rescue
    ArgumentError -> %{}
  end

  @doc """
  The views of those of `ids` that are in `chunk`, by id, each with the tick it
  is as of (`tick`): an observer takes the frames after it.
  """
  def views(table, chunk, ids) do
    # Read before the views: a frame is published after them, so each is at
    # least as new as this one, and what changes meanwhile says so itself.
    newest = :ets.lookup_element(table, :frame_tick, 2, 0)

    rows =
      for id <- ids,
          {_, tick, view} <- :ets.lookup(table, {:entity, id}),
          in_chunk?(view.chunk, chunk),
          do: {id, max(tick, newest), view}

    {since, sheet} =
      if Enum.any?(rows, fn {_, _, view} -> sheeted?(view) end),
        do: sheet(table, chunk),
        else: {0, <<>>}

    # A mob its chunk's sheet no longer names just left it.
    for {id, tick, view} <- rows, view = placed(view, id, sheet), into: %{} do
      {id, Map.put(view, :tick, max(tick, since))}
    end
  rescue
    ArgumentError -> %{}
  end

  defp sheeted?(%{sheet: true}), do: true
  defp sheeted?(_view), do: false

  defp sheet(table, chunk) do
    case :ets.lookup(table, {:sheet, chunk}) do
      [{_, tick, sheet, _}] -> {tick, sheet}
      [] -> {0, <<>>}
    end
  end

  defp placed(%{sheet: true} = view, id, sheet) do
    entry = Sheet.find(sheet, id)
    if entry, do: Sheet.row(view, entry)
  end

  defp placed(view, _id, _sheet), do: view

  # A chunk's still entities have a row of their own.
  defp in_chunk?({x, z}, {x, z, :still}), do: true
  defp in_chunk?(at, chunk), do: at == chunk

  @doc """
  What decides who observes the entities in `chunk`: of each its id, flags
  (1 a player, 2 a spectator, 4 one with another's eyes), tracking range in
  chunks, ownership generation, x and z, its tracker and what tells the map in
  an item frame from another, as `Valimc.Session.EntitySight` reads them.
  """
  def sights(table, chunk) do
    others = :ets.lookup_element(table, {:sights, chunk}, 2, <<>>)

    case :ets.lookup_element(table, {:sheet, chunk}, 4, <<>>) do
      native when others == <<>> -> native
      native -> others <> native
    end
  end

  @ranges %{
    item: Valimc.Data.EntityTypes.tracking_range("item"),
    orb: Valimc.Data.EntityTypes.tracking_range("experience_orb"),
    player: Valimc.Data.EntityTypes.tracking_range("player")
  }

  # What the rows of a chunk say of its views, in one look at each: a crowd's
  # chunks hold many, and all of them moved.
  defp survey([], sights, ids, touches, colliders), do: {ids, sights, touches, colliders}

  defp survey([{id, view} = entry | rest], sights, ids, touches, colliders) do
    touches = if touched?(view), do: [entry | touches], else: touches

    # Physics reads only solid boxes, without copying item or mob metadata.
    colliders =
      case view do
        %{collider: box, ownership_generation: hops} when box != nil ->
          [{id, {hops, box}} | colliders]

        _ ->
          colliders
      end

    survey(rest, sight(sights, id, view), [id | ids], touches, colliders)
  end

  defp sight(sights, _id, %{sheet: true}), do: sights

  defp sight(sights, id, %{kind: kind, at: {x, _, z}} = view) do
    <<sights::binary, id::32-signed, flags(view),
      Map.get(view, :range) || Map.get(@ranges, kind, 0)::16,
      Map.get(view, :ownership_generation, 0)::64, x::float-64, z::float-64,
      Map.get(view, :tracker, 0)::64-signed, Observer.framed(view)::32>>
  end

  # One nobody can see.
  defp sight(sights, _id, _view), do: sights

  @doc false
  def flags(%{kind: :player} = view),
    do: 1 + if(view.spectator, do: 2, else: 0) + if(view.away, do: 4, else: 0)

  def flags(_view), do: 0

  defp publish_colliders(table, key, stamp, colliders) do
    colliders = Map.new(colliders)

    case :ets.lookup(table, key) do
      [{_, _, ^colliders}] -> :ok
      [] when colliders == %{} -> :ok
      _ when colliders == %{} -> :ets.delete(table, key)
      _ -> :ets.insert(table, {key, stamp, colliders})
    end
  end

  defp publish_touches(table, key, []), do: :ets.delete(table, key)
  defp publish_touches(table, key, touches), do: :ets.insert(table, {key, Map.new(touches)})

  defp touched?(%{kind: kind}) when kind in [:item, :orb], do: true
  defp touched?(%{takeable: true}), do: true
  defp touched?(_view), do: false

  @doc "The views in `chunk` that a player's touch can take, by id."
  def touches(table, chunk) do
    :ets.lookup_element(table, {:touches, chunk}, 2, %{})
  rescue
    ArgumentError -> %{}
  end

  @doc "Solid collider observations in one chunk, with their publication stamp."
  def colliders(table, chunk) do
    case :ets.lookup(table, {:colliders, chunk}) do
      [{_, stamp, boxes}] -> {stamp, boxes}
      [] -> {nil, %{}}
    end
  rescue
    ArgumentError -> {nil, %{}}
  end

  @doc "The solid-collider stamp, without copying the boxes."
  def collider_stamp(table, chunk) do
    # Most chunks have no such row, which must not cost an exception.
    :ets.lookup_element(table, {:colliders, chunk}, 2, nil)
  rescue
    ArgumentError -> nil
  end

  @doc """
  The frames of `table` after tick `last`: `{:ok, newest, [{tick, frame}]}`,
  or `{:gap, newest}` when the ring no longer holds them all. `last` nil (a
  region the observer starts reading) or past the newest (an owner that came
  back) reads none.
  """
  def frames(table, last) do
    newest =
      case :ets.lookup(table, :frame_tick) do
        [{:frame_tick, tick}] -> tick
        [] -> 0
      end

    cond do
      last == nil or last >= newest ->
        {:ok, newest, []}

      newest - last > @ring ->
        {:gap, newest}

      true ->
        frames =
          for tick <- (last + 1)..newest,
              [{_, ^tick, frame}] <- [:ets.lookup(table, {:frame, rem(tick, @ring)})],
              do: {tick, frame}

        {:ok, newest, frames}
    end
  end

  @doc "The owner's view of entity `id`, or nil."
  def view(table, id) do
    moved(table, :ets.lookup_element(table, {:entity_source, id}, 2, nil))
  rescue
    ArgumentError -> nil
  end

  @doc "The owner's views (its store's), by id."
  def source(table) do
    table
    |> :ets.match({{:entity_source, :"$1"}, :"$2"})
    |> Map.new(fn [id, view] -> {id, moved(table, view)} end)
  end

  # A native mob's view where its chunk's sheet has it.
  defp moved(table, %{entity_id: id, chunk: chunk, body: %NativeBody{}} = view) do
    case table |> sheet(chunk) |> elem(1) |> Sheet.find(id) do
      nil -> view
      entry -> Sheet.view(view, entry)
    end
  end

  defp moved(_table, view), do: view

  def source(table, :items), do: source(table)

  @doc "The owner's views of its items alone."
  def items(table) do
    :ets.select(table, [
      {{{:entity_source, :_}, :"$1"}, [{:==, {:map_get, :kind, :"$1"}, :item}], [:"$1"]}
    ])
  end
end
