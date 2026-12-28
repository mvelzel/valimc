defmodule Valimc.Entity.Spatial do
  @moduledoc """
  Owner-local chunk membership and exact solid boxes; queries fetch live
  store entries.

  `chunks` holds the ids by kind, then chunk: most sections hold no orb and no
  object, and what looks for them each tick asks once and not chunk by chunk.

  Resting items (VMC-081l): `awake` holds, per chunk, the items that are
  not resting. A view change of an item wakes it, whatever changed, and only
  `rest/5` takes one out, so a store path that forgets resting can only
  leave an item awake. `resting` holds each resting item's chunk, the
  chunk clock at which its age reaches 6000 (`due`, nil for an unlimited
  age) and the chunks its tick reads (`deps`); `due` indexes those clocks
  per chunk and `deps` the resting items per chunk they read, with the
  chunk's publication as it was when they last rested on it, and `border`
  the world border they rest under.

  `vehicles` holds the ids of the boats and minecarts (VMC-046b2), empty in
  most sections: whatever looks for vehicles, their riders or their chests
  starts there. `ridden` holds those of the mobs players ride (VMC-046c2).

  `items` counts the changes that can change which items merge: an item
  added or gone, moved, or its stack or merge eligibility changed (not its
  velocity or counters alone).

  Objects nothing runs from tick to tick (`Body.still?/1`, VMC-051c) are
  filed under the kind `:still`, not `:object`: a scan of a chunk's objects
  passes them by, and what does reach them (a projectile, an explosion)
  asks for them. `checks` holds the ids of the attached ones by the tick of
  101 their support is looked at, `frames` the item frames of each cell with
  their facing, what they show a comparator, whether they are fixed and the
  id of the map in them, `paintings` the paintings over each cell, and
  `cushions` whether somebody sits on each cushion (VMC-034r).
  """
  alias Valimc.Data.Box
  alias Valimc.Entity.{Body, Cushion, Hanging}

  @hangings Hanging.types()
  @cushion Cushion.type()
  # `BlockAttachedEntity.tick`: `ticksSinceLastCheck++ >= 100`.
  @check 101

  defstruct chunks: %{},
            solids: %{},
            vehicles: %{},
            ridden: %{},
            types: %{},
            awake: %{},
            items: 0,
            resting: %{},
            due: %{},
            deps: %{},
            border: nil,
            checks: %{},
            frames: %{},
            paintings: %{},
            cushions: %{}

  def put(index, id, old, view) do
    before = if old, do: {old.chunk, filed(old)}
    after_key = if view, do: {view.chunk, filed(view)}

    chunks =
      if before == after_key do
        index.chunks
      else
        index.chunks |> unfile(before, id) |> file(after_key, id)
      end

    index = unrest(index, id)

    awake =
      index.awake
      |> then(
        &if(old != nil and old.kind == :item, do: delete_present(&1, old.chunk, id), else: &1)
      )
      |> then(&if(view != nil and view.kind == :item, do: insert(&1, view.chunk, id), else: &1))

    solids =
      case view do
        %{kind: kind, body: body, at: at} when kind in [:mob, :object] ->
          case Valimc.Entity.Body.collider(body, at) do
            nil -> Map.delete(index.solids, id)
            box -> Map.put(index.solids, id, box)
          end

        _ ->
          Map.delete(index.solids, id)
      end

    vehicles =
      case {vehicle?(old), vehicle?(view)} do
        {same, same} -> index.vehicles
        {_, true} -> Map.put(index.vehicles, id, true)
        _ -> Map.delete(index.vehicles, id)
      end

    ridden =
      case {ridden?(old), ridden?(view)} do
        {same, same} -> index.ridden
        {_, true} -> Map.put(index.ridden, id, true)
        _ -> Map.delete(index.ridden, id)
      end

    types =
      case {type(old), type(view)} do
        {same, same} -> index.types
        {before, after_type} -> index.types |> count(before, -1) |> count(after_type, 1)
      end

    items = if merge_change?(old, view), do: index.items + 1, else: index.items

    hang(
      %{
        index
        | chunks: chunks,
          solids: solids,
          vehicles: vehicles,
          ridden: ridden,
          types: types,
          awake: awake,
          items: items
      },
      id,
      old,
      view
    )
  end

  defp filed(%{kind: :object, type: type}), do: if(Body.still?(type), do: :still, else: :object)
  defp filed(%{kind: kind}), do: kind

  defp hang(index, id, old, view) do
    case {hung(old), hung(view)} do
      {same, same} -> index
      {before, now} -> index |> unhang(id, before) |> rehang(id, now)
    end
  end

  defp hung(%{type: type, body: %Body{data: data} = body}) when type in @hangings do
    if Hanging.frame?(type),
      do: {data.cell, {data.facing, Hanging.signal(body), data.fixed, map(body)}},
      else: Hanging.cells(body)
  end

  defp hung(%{type: @cushion, body: %Body{passengers: riders}}), do: {:cushion, riders != []}
  defp hung(_view), do: nil

  defp map(body), do: with({id, _} <- Hanging.framed(body), do: id)

  defp unhang(index, _id, nil), do: index

  defp unhang(index, id, hung) do
    index = %{index | checks: delete(index.checks, rem(id, @check), id)}

    case hung do
      {:cushion, _} ->
        %{index | cushions: Map.delete(index.cushions, id)}

      {cell, _} ->
        case Map.delete(Map.fetch!(index.frames, cell), id) do
          none when none == %{} -> %{index | frames: Map.delete(index.frames, cell)}
          left -> %{index | frames: Map.put(index.frames, cell, left)}
        end

      cells ->
        %{index | paintings: Enum.reduce(cells, index.paintings, &delete(&2, &1, id))}
    end
  end

  defp rehang(index, _id, nil), do: index

  defp rehang(index, id, hung) do
    index = %{index | checks: insert(index.checks, rem(id, @check), id)}

    case hung do
      {:cushion, ridden} ->
        %{index | cushions: Map.put(index.cushions, id, ridden)}

      {cell, frame} ->
        %{
          index
          | frames: Map.update(index.frames, cell, %{id => frame}, &Map.put(&1, id, frame))
        }

      cells ->
        %{index | paintings: Enum.reduce(cells, index.paintings, &insert(&2, &1, id))}
    end
  end

  @doc "The hanging entities whose boxes fill one of `cells`."
  def hung(%{checks: checks}, _cells) when checks == %{}, do: []

  def hung(%{frames: frames, paintings: paintings}, cells) do
    for cell <- cells,
        id <- Map.keys(Map.get(frames, cell, %{})) ++ Enum.to_list(Map.get(paintings, cell, [])),
        do: id
  end

  @doc "The turn of 101 whose attached entities are looked at on `tick`."
  def turn(tick), do: Integer.mod(tick, @check)

  @doc "The attached entities whose support is looked at on `turn/1`."
  def checks(index, turn), do: index.checks |> Map.get(turn, []) |> Enum.to_list()

  defp merge_change?(%{kind: :item} = old, %{kind: :item} = view),
    do:
      old.at != view.at or old.count != view.count or old.merge_key != view.merge_key or
        old.merge_open != view.merge_open

  defp merge_change?(%{kind: :item}, _view), do: true
  defp merge_change?(_old, %{kind: :item}), do: true
  defp merge_change?(_old, _view), do: false

  @doc "The ids of the items: awake or resting."
  def items(%{awake: awake, resting: resting}) when awake == %{} and resting == %{}, do: []

  def items(%{awake: awake, resting: resting}),
    do: Map.keys(resting) ++ for({_, ids} <- awake, id <- ids, do: id)

  @doc "How many items the index holds."
  def item_count(index) do
    Enum.reduce(of_kind(index, :item), 0, fn {_, ids}, n -> n + MapSet.size(ids) end)
  end

  @doc """
  Item `id` in `chunk` rests: it leaves the chunk's awake items until its
  chunk clock reaches `due` (nil: never) or a chunk of `deps` (`[{chunk,
  publication}]`, the publications its tick read) is published again.
  """
  def rest(index, id, chunk, due, deps) do
    index = unrest(index, id)

    due_index =
      if due == nil,
        do: index.due,
        else:
          Map.update(
            index.due,
            chunk,
            :gb_sets.singleton({due, id}),
            &:gb_sets.add({due, id}, &1)
          )

    deps_index =
      Enum.reduce(deps, index.deps, fn {dep, publication}, acc ->
        Map.update(acc, dep, {publication, MapSet.new([id])}, fn {seen, ids} ->
          {seen, MapSet.put(ids, id)}
        end)
      end)

    %{
      index
      | awake: delete_present(index.awake, chunk, id),
        resting: Map.put(index.resting, id, {chunk, due, Enum.map(deps, &elem(&1, 0))}),
        due: due_index,
        deps: deps_index
    }
  end

  @doc "Item `id` is awake again (it is in the index)."
  def wake(index, id) do
    case index.resting do
      %{^id => {chunk, _, _}} -> %{unrest(index, id) | awake: insert(index.awake, chunk, id)}
      _ -> index
    end
  end

  @doc "Whether item `id` rests."
  def resting?(index, id), do: is_map_key(index.resting, id)

  @doc "The awake items in `chunks`, ids only."
  def awake(index, chunks),
    do: for(ids <- members(index.awake, chunks), id <- ids, do: id)

  @doc "The ids that tick outside Rust, each with its chunk: awake items, orbs and objects."
  def awake_or_moving(index) do
    for({chunk, ids} <- index.awake, do: {ids, chunk}) ++
      for kind <- [:object, :orb], {chunk, ids} <- of_kind(index, kind), do: {ids, chunk}
  end

  @doc """
  The ids of the items, orbs and objects in the chunks `near?` takes. What a
  section holds is mostly in a few chunks, or is mobs.
  """
  def loose(index, near?) do
    for kind <- [:item, :orb, :object],
        {chunk, ids} <- of_kind(index, kind),
        near?.(chunk),
        id <- ids,
        do: id
  end

  @doc "The ids of the objects, still ones among them, chunk by chunk."
  def objects(index) do
    for kind <- [:object, :still], {_, ids} <- of_kind(index, kind), id <- ids, do: id
  end

  @doc "Whether `id` is an awake item of `chunk`."
  def awake?(index, chunk, id) do
    case index.awake do
      %{^chunk => ids} -> MapSet.member?(ids, id)
      _ -> false
    end
  end

  @doc """
  The resting items of `chunk` whose `due` clock is at most `clock`, in
  due order; they stay resting.
  """
  def due(index, chunk, clock) do
    case index.due do
      %{^chunk => set} -> take_due(:gb_sets.iterator(set), clock, [])
      _ -> []
    end
  end

  defp take_due(iterator, clock, acc) do
    case :gb_sets.next(iterator) do
      {{due, id}, next} when due <= clock -> take_due(next, clock, [id | acc])
      _ -> Enum.reverse(acc)
    end
  end

  @doc """
  The resting items to wake: every one when `border` is not the border they
  rest under, else those that read a chunk whose publication (`publication`
  gives it by chunk) is not the one they rested on. The index forgets those
  chunks and takes `border`.
  """
  def stale(%{resting: resting, border: border} = index, border, _publication)
      when map_size(resting) == 0,
      do: {[], index}

  def stale(%{resting: resting} = index, border, _publication)
      when map_size(resting) == 0,
      do: {[], %{index | border: border}}

  def stale(%{border: border} = index, border, publication) do
    {ids, deps} =
      Enum.reduce(index.deps, {[], index.deps}, fn {chunk, {seen, ids}}, {acc, deps} ->
        if publication.(chunk) === seen,
          do: {acc, deps},
          else: {MapSet.to_list(ids) ++ acc, Map.delete(deps, chunk)}
      end)

    if ids == [],
      do: {[], index},
      else: {Enum.filter(Enum.uniq(ids), &is_map_key(index.resting, &1)), %{index | deps: deps}}
  end

  def stale(index, border, _publication),
    do: {Map.keys(index.resting), %{index | border: border}}

  # Item `id` rests no more: it leaves the due clocks and dependencies.
  defp unrest(index, id) do
    case index.resting do
      %{^id => {chunk, due, deps}} ->
        due_index =
          case {due, index.due} do
            {nil, due_index} ->
              due_index

            {due, %{^chunk => set}} ->
              set = :gb_sets.del_element({due, id}, set)

              if :gb_sets.is_empty(set),
                do: Map.delete(index.due, chunk),
                else: Map.put(index.due, chunk, set)

            {_, due_index} ->
              due_index
          end

        deps_index =
          Enum.reduce(deps, index.deps, fn dep, acc ->
            case acc do
              %{^dep => {seen, ids}} ->
                ids = MapSet.delete(ids, id)

                if MapSet.size(ids) == 0,
                  do: Map.delete(acc, dep),
                  else: Map.put(acc, dep, {seen, ids})

              _ ->
                acc
            end
          end)

        %{index | resting: Map.delete(index.resting, id), due: due_index, deps: deps_index}

      _ ->
        index
    end
  end

  defp vehicle?(%{body: body}), do: Valimc.Entity.Body.vehicle?(body)
  defp vehicle?(_view), do: false

  @doc "The ids of the boats and minecarts, in order."
  def vehicles(%{vehicles: vehicles}) when map_size(vehicles) == 0, do: []
  def vehicles(%{vehicles: vehicles}), do: Enum.sort(Map.keys(vehicles))

  @doc "The ids of the cushions somebody sits on, or of `all`, in order."
  def cushions(index, all \\ false)
  def cushions(%{cushions: cushions}, _all) when map_size(cushions) == 0, do: []

  def cushions(%{cushions: cushions}, all),
    do: Enum.sort(for {id, ridden} <- cushions, all or ridden, do: id)

  defp ridden?(%{body: %{players: [_ | _]}}), do: true
  defp ridden?(_view), do: false

  @doc "The ids of the mobs players ride, in order."
  def ridden(%{ridden: ridden}) when map_size(ridden) == 0, do: []
  def ridden(%{ridden: ridden}), do: Enum.sort(Map.keys(ridden))

  defp type(%{body: %{type: type}}), do: type
  defp type(_view), do: nil
  defp count(types, nil, _delta), do: types

  defp count(types, type, delta) do
    case Map.get(types, type, 0) + delta do
      0 -> Map.delete(types, type)
      n -> Map.put(types, type, n)
    end
  end

  def has_type?(index, type), do: Map.has_key?(index.types, type)

  defp file(chunks, nil, _id), do: chunks

  defp file(chunks, {chunk, kind}, id),
    do: Map.put(chunks, kind, insert(Map.get(chunks, kind, %{}), chunk, id))

  defp unfile(chunks, nil, _id), do: chunks

  defp unfile(chunks, {chunk, kind}, id) do
    case delete(Map.fetch!(chunks, kind), chunk, id) do
      none when none == %{} -> Map.delete(chunks, kind)
      left -> Map.put(chunks, kind, left)
    end
  end

  defp insert(chunks, key, id), do: Map.update(chunks, key, MapSet.new([id]), &MapSet.put(&1, id))

  defp delete(chunks, key, id) do
    case MapSet.delete(Map.fetch!(chunks, key), id) do
      set when map_size(set.map) == 0 -> Map.delete(chunks, key)
      set -> Map.put(chunks, key, set)
    end
  end

  @doc "Whether the index holds no entity that is not a mob."
  def only_mobs?(%{chunks: chunks}) when map_size(chunks) == 0, do: true
  def only_mobs?(%{chunks: %{mob: _} = chunks}), do: map_size(chunks) == 1
  def only_mobs?(_index), do: false

  @doc "The ids of the entities of `kind` in `chunk`."
  def ids(index, chunk, kind), do: Map.get(of_kind(index, kind), chunk, [])

  @doc "The ids of the entities of `kind` by chunk, for those that have any."
  def of_kind(%{chunks: chunks}, kind), do: Map.get(chunks, kind, %{})

  def in_chunks(index, entries, chunks, kind) do
    for ids <- members(of_kind(index, kind), chunks),
        id <- ids,
        do: {id, Map.fetch!(entries, id)}
  end

  def count_in_chunks(index, chunks, kind) do
    index
    |> of_kind(kind)
    |> members(chunks)
    |> Enum.reduce(0, fn ids, n -> n + MapSet.size(ids) end)
  end

  # The id sets of `chunks`. A section simulates up to 64 chunks and mostly has
  # entities in a few: the smaller side is walked.
  defp members(by_chunk, _chunks) when by_chunk == %{}, do: []

  defp members(by_chunk, chunks) do
    if is_struct(chunks, MapSet) and map_size(by_chunk) < MapSet.size(chunks),
      do: for({chunk, ids} <- by_chunk, chunk in chunks, do: ids),
      else: for(chunk <- chunks, ids = by_chunk[chunk], do: ids)
  end

  def colliders(index, entries, area) do
    for {id, box} <- index.solids,
        Box.intersects?(area, box),
        do: {id, Map.fetch!(entries, id)}
  end

  defp delete_present(chunks, key, id) do
    case chunks do
      %{^key => _} -> delete(chunks, key, id)
      _ -> chunks
    end
  end
end
