defmodule Valimc.Session.EntitySight do
  @moduledoc """
  Which published entities a connection observes (VMC-081i, VMC-057b): its
  desired set, kept on change as vanilla's
  `ChunkMap.TrackedEntity.updatePlayer` is.

  It reads the sights of the chunks near the player
  (`Valimc.Entity.Publication`), a few numbers an entity in one binary a
  chunk, and no view: two hundred players among each other would copy forty
  thousand views at every update. What it knows of an entity is its sight
  (`Observer.sight/2`), which stays the same while the entity only moves; the
  views of those to spawn are read then (`views/3`). An observer that walks
  looks at every chunk again each tick, so native code picks what it sees
  (`Valimc.Native.observer_seen/2`), and only a chunk where that is another
  binary than before is read here (VMC-100).

  A chunk is looked at again when its revision changed, and every chunk when
  the observer moved or its view or game mode changed. `touched` names those
  whose sight is another, which an observer examines, or is `:all`.

  A player that steps from one section to another is in neither for a moment:
  the one it left may publish before the one it enters, and between two groups
  up to a tick apart. So one that no chunk holds any more, though it is online
  and near, stays as last seen for three more updates (`held`, VMC-097l);
  removed at once, a client would draw it blink and lose its hurt colour and
  pose.
  """
  import Bitwise
  alias Valimc.Entity.{Observer, Publication}
  alias Valimc.Native
  alias Valimc.Player.{ChunkView, PlayerList}
  alias Valimc.Session.Replication
  alias Valimc.World.Directory

  defstruct me: nil,
            chunks: nil,
            sections: %{},
            desired: %{},
            count: 0,
            held: %{}

  @hold 3
  @max_sections 64
  @nowhere %{table: nil, revision: nil, rows: %{}}

  @doc """
  What decides whom the player of a connection sees: its id, place, chunk
  view and whether it spectates.
  """
  def me(%{player: player, view: view}) do
    {_, distance} = view || {nil, 0}

    %{
      id: player.entity_id,
      x: player.x,
      z: player.z,
      view: view,
      spectator: Map.get(player, :spectator, false),
      reach: 16 * distance,
      scale: Replication.entity_scale()
    }
  end

  @doc """
  The sights of what `me` sees in `chunks` (a set: those its client has) of the
  sections `regions`: `{sight, desired, touched}`.
  """
  def look(%__MODULE__{} = last, regions, chunks, me, lookup \\ &Directory.lookup/1) do
    same = last.chunks == chunks
    # `:kept` reuses what it knows of a chunk that did not change.
    how = if last.me == me, do: :kept, else: :again

    routes = regions |> Enum.sort() |> Enum.take(@max_sections) |> Enum.map(&route(&1, lookup))

    {sections, changes} =
      Enum.reduce(routes, {%{}, {[], []}}, fn {key, table, revision}, {sections, changes} ->
        case last.sections do
          %{^key => %{table: ^table, revision: ^revision} = section} when same and how == :kept ->
            {Map.put(sections, key, section), changes}

          _ ->
            known = Map.get(last.sections, key, @nowhere)
            {section, changes} = section(key, table, revision, known, chunks, how, me, changes)
            {Map.put(sections, key, section), changes}
        end
      end)

    {old, new} =
      for {key, %{rows: rows}} <- last.sections,
          not is_map_key(sections, key),
          reduce: changes,
          do: (changes -> gone(rows, changes))

    next = %{last | me: me, chunks: chunks, sections: sections}
    {next, touched} = desire(next, old, new)
    hold(next, touched, old)
  end

  @doc "A player left the game: it is not held as one between two sections is."
  def forget(%__MODULE__{} = sight, id), do: %{sight | held: Map.delete(sight.held, id)}

  @doc """
  The views of `ids`, of those that `desired` names: `%{id => view}`. One
  that just left its chunk, and a player no longer online, has none.
  """
  def views(%__MODULE__{sections: sections}, desired, ids) do
    ids
    |> Enum.group_by(fn id -> elem(desired[id], 0) end)
    |> Enum.reduce(%{}, fn {{key, chunk, _}, ids}, views ->
      case sections do
        %{^key => %{table: table}} when table != nil ->
          table
          |> Publication.views(chunk, ids)
          |> Map.filter(fn {_, view} -> online?(view) end)
          |> Map.merge(views)

        _ ->
          views
      end
    end)
  end

  # A player whose connection is gone may stay published until its group's
  # next tick.
  defp online?(%{kind: :player, pid: pid}), do: :ets.member(PlayerList, pid)
  defp online?(_view), do: true

  defp route(key, lookup) do
    case lookup.(key) do
      {_, _, %{publication: table}} -> {key, table, Publication.revision(table)}
      _ -> {key, nil, nil}
    end
  rescue
    ArgumentError -> {key, nil, nil}
  end

  # The section's chunks as they are now, and with `changes` what `me` saw
  # of those that changed and sees now, `{[{kept, binary}], [kept]}`, without
  # what it sees as before.
  defp section(key, table, revision, known, wanted, how, me, changes) do
    # All of a table another took the place of went.
    {rows, before} =
      if known.table == table, do: {known.rows, changes}, else: {%{}, gone(known.rows, changes)}

    index = if revision == nil, do: %{}, else: Publication.index(table)
    # Chunks that hold nothing any more.
    empty = for {chunk, _} <- rows, not is_map_key(index, chunk), do: chunk
    {emptied, held} = if empty == [], do: {%{}, rows}, else: Map.split(rows, empty)

    {now, changes} =
      Enum.reduce(index, {held, gone(emptied, before)}, fn {chunk, at}, {now, changes} = acc ->
        row = Map.get(now, chunk, {nil, <<>>, nil, <<>>})

        cond do
          not MapSet.member?(wanted, column(chunk)) ->
            if is_map_key(now, chunk),
              do: {Map.delete(now, chunk), gone(%{chunk => row}, changes)},
              else: acc

          how == :kept and elem(row, 0) == at ->
            acc

          true ->
            {last, binary, was, saw} = row
            sights = if last == at, do: binary, else: Publication.sights(table, chunk)
            seen = seen(sights, me)

            if last == at and seen == saw do
              acc
            else
              place = {key, chunk, elem(revision, 0)}
              now = Map.put(now, chunk, {at, sights, place, seen})

              if seen == saw do
                {now, changes}
              else
                {gone, come} = changed(saw, was, seen, place)
                {old, new} = changes
                {now, {[{gone, binary} | old], [come | new]}}
              end
            end
        end
      end)

    {%{table: table, revision: revision, rows: now}, changes}
  rescue
    # The table went with its owner.
    ArgumentError -> {@nowhere, gone(known.rows, changes)}
  end

  # `changes` once all that was seen of `rows` is gone.
  defp gone(rows, {old, new}) do
    old =
      for {_, {_, binary, place, saw}} when saw != <<>> <- rows,
          reduce: old,
          do: (old -> [{sights(saw, place), binary} | old])

    {old, new}
  end

  # A chunk's still entities have a row of their own (`Publication`).
  defp column({cx, cz, :still}), do: {cx, cz}
  defp column(chunk), do: chunk

  # What of the sights in `binary` `me` observes: in range, a player only as
  # shown (`near?/4`, `shown?/3`), without what changes as an entity moves.
  defp seen(<<>>, _me), do: <<>>
  defp seen(_binary, %{view: nil}), do: <<>>

  defp seen(binary, %{view: {centre, distance}} = me),
    do:
      Native.observer_seen(
        binary,
        {me.id, me.x * 1.0, me.z * 1.0, me.spectator, centre, distance, me.scale}
      )

  # What `seen/2` picked, each with its sight (`Observer.sight/2`).
  defp sights(
         <<id::32-signed, player, generation::64, tracker::64-signed, framed::32, rest::binary>>,
         place
       ),
       do: [{id, {place, tracker, framed, generation, player == 1}} | sights(rest, place)]

  defp sights(<<>>, _place), do: []

  # Of what was seen of a chunk what went and what came: in a crowd one that
  # enters or leaves a chunk is one of many there, and only that one is read.
  defp changed(old, place, new, place) do
    {gone, come} = Native.observer_changed(old, new)
    {sights(gone, place), sights(come, place)}
  end

  defp changed(old, was, new, place), do: {sights(old, was), sights(new, place)}

  @doc """
  Whether `me` sees an entity at `x`, `z` whose type vanilla tracks `range`
  chunks away (VMC-070): within the lesser of that, scaled by
  `entity-broadcast-range-percentage`, and the view distance, in a tracked
  chunk. Vanilla also waits until that chunk was sent; only sent chunks are
  looked at here (`look/5`).
  """
  # A type of no range is never sent (a marker, VMC-051c3).
  def near?(_me, _x, _z, 0), do: false
  def near?(%{view: nil}, _x, _z, _range), do: false

  def near?(me, x, z, range) do
    limit = min(div(16 * range * me.scale, 100), me.reach)
    dx = x - me.x
    dz = z - me.z

    dx * dx + dz * dz <= limit * limit and
      ChunkView.contains?(me.view, {floor(x) >>> 4, floor(z) >>> 4})
  end

  @doc """
  Whether an entity of `flags` (`Publication.sights/2`) is shown to `me`: another
  player; a spectator only to spectators, and only while it has its own eyes, as
  vanilla's `ServerPlayer.broadcastToPlayer`.
  """
  def shown?(_me, _id, flags) when (flags &&& 1) == 0, do: true

  def shown?(me, id, flags),
    do: id != me.id and ((flags &&& 2) == 0 or (me.spectator and (flags &&& 4) == 0))

  defp desire(next, [], []), do: {next, []}

  defp desire(next, old, new) do
    dropped = for {list, _} <- old, {id, _} <- list, do: id
    added = for list <- new, entry <- list, do: entry
    count = next.count - length(dropped) + length(added)

    if count > Observer.max_visible() or next.count != map_size(next.desired) do
      whole(next, count)
    else
      desired = next.desired |> Map.drop(dropped) |> Map.merge(Map.new(added))

      if map_size(desired) == count do
        touched =
          for id <- Enum.uniq(dropped ++ Enum.map(added, &elem(&1, 0))),
              desired[id] != next.desired[id],
              do: id

        {%{next | desired: desired, count: count}, touched}
      else
        # One entity in two rows: chunk order and generations decide.
        whole(next, count)
      end
    end
  end

  # At most `Observer.max_visible/0`, in chunk order, of two sections that
  # publish one entity (a handoff) the newer owner's.
  defp whole(next, count) do
    limit = Observer.max_visible()

    rows =
      for {_, %{rows: rows}} <- next.sections,
          {chunk, {_, _, place, seen}} <- rows,
          do: {chunk, sights(seen, place)}

    desired =
      rows
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.reduce(%{}, fn {_, sees}, acc ->
        if map_size(acc) == limit,
          do: acc,
          else:
            sees
            |> Enum.sort()
            |> Enum.take(limit - map_size(acc))
            |> Map.new()
            |> Map.merge(acc, &newer/3)
      end)

    {%{next | desired: desired, count: count}, :all}
  end

  defp newer(_id, sight, old), do: if(elem(sight, 3) > elem(old, 3), do: sight, else: old)

  defp hold(next, touched, old) do
    if next.held == %{} and (old == [] or touched == []) do
      {next, next.desired, touched}
    else
      held = Map.merge(aged(next), missed(next, old))
      let_go = for {id, _} <- next.held, not is_map_key(held, id), do: id
      touched = if touched == :all, do: :all, else: Enum.uniq(let_go ++ touched)
      sights = Map.new(held, fn {id, {sight, _place, _left}} -> {id, sight} end)
      {%{next | held: held}, Map.merge(sights, next.desired), touched}
    end
  end

  defp aged(%{held: held, desired: desired, me: me}) do
    for {id, {sight, {x, z, range} = place, left}} <- held,
        left > 1 and not is_map_key(desired, id) and near?(me, x, z, range),
        into: %{},
        do: {id, {sight, place, left - 1}}
  end

  # The players of the last update that no row holds now, near where they
  # were.
  defp missed(%{desired: desired, sections: sections, me: me}, old) do
    for {list, binary} <- old,
        {id, sight} when elem(sight, 4) <- list,
        not is_map_key(desired, id),
        {x, z, range} = place <- [place(binary, id)],
        near?(me, x, z, range),
        not published?(sections, id),
        into: %{},
        do: {id, {sight, place, @hold}}
  end

  defp published?(sections, id) do
    Enum.any?(sections, fn {_, %{rows: rows}} ->
      Enum.any?(rows, fn {_, {_, binary, _, _}} -> place(binary, id) != nil end)
    end)
  end

  defp place(
         <<id::32-signed, _, range::16, _::64, x::float-64, z::float-64, _::96, _::binary>>,
         id
       ),
       do: {x, z, range}

  defp place(<<_::344, rest::binary>>, id), do: place(rest, id)
  defp place(<<>>, _id), do: nil
end
