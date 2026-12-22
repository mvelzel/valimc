defmodule Valimc.Entity.ItemMerges do
  @moduledoc "Atomic bounded same-owner merge plans; persist the result before publication."
  alias Valimc.Data.Grid
  alias Valimc.Entity.ItemMotionState
  alias Valimc.{Entity.ItemMerge, Entity.Store}

  # The blocks around an item's that hold what it may merge with (`near?/2`
  # reaches 0.75 blocks).
  @around for dx <- -1..1, dz <- -1..1, do: {dx, dz}
  @most 32

  @doc """
  Merge what lies near its like, at most 32 pairs: `{store, changes}`. The rest
  waits for the next pass, which a merge asks for.
  """
  def merge_near(items) do
    {items, changes} =
      Enum.reduce(candidates(items), {items, []}, fn pair, {current, changes} ->
        case merge(current, pair) do
          {:ok, next, change} -> {next, [change | changes]}
          {:error, _} -> {current, changes}
        end
      end)

    {items, Enum.reverse(changes)}
  end

  @doc """
  At most 32 disjoint pairs of owned items that merge, the lowest uuids first,
  each with the lowest it can take. Items are looked up by stack and block, so
  the cost follows how many there are, not how many pairs they could form.
  """
  def candidates(items) do
    cells =
      Enum.group_by(
        for({id, %{kind: :item, merge_open: true} = view} <- items.views, do: {id, view}),
        fn {_, view} -> cell(view) end
      )

    crowded =
      for {cell, here} <- cells, crowded?(cells, cell, here), item <- here, do: item

    crowded
    |> Enum.sort_by(fn {_, view} -> view.uuid end)
    |> discover(cells, MapSet.new(), [])
    |> Enum.reverse()
    |> Enum.map(fn {a, b} ->
      %{a: {a, items.entries[a].revision}, b: {b, items.entries[b].revision}}
    end)
  end

  defp cell(%{merge_key: key, at: {x, _, z}}), do: {key, floor(x), floor(z)}

  defp crowded?(_cells, _cell, [_, _ | _]), do: true

  defp crowded?(cells, {key, x, z}, _here) do
    Enum.any?(@around, fn {dx, dz} ->
      {dx, dz} != {0, 0} and is_map_key(cells, {key, x + dx, z + dz})
    end)
  end

  defp discover([], _cells, _taken, pairs), do: pairs
  defp discover(_, _cells, _taken, pairs) when length(pairs) == @most, do: pairs

  defp discover([{id, view} | rest], cells, taken, pairs) do
    with false <- id in taken,
         {other, _} <- partner(view, cells, taken) do
      discover(rest, cells, MapSet.put(taken, other), [{id, other} | pairs])
    else
      _ -> discover(rest, cells, taken, pairs)
    end
  end

  defp partner(view, cells, taken) do
    {key, x, z} = cell(view)

    near =
      for {dx, dz} <- @around,
          {id, other} <- Map.get(cells, {key, x + dx, z + dz}, []),
          other.uuid > view.uuid,
          other.count + view.count <= view.merge_max,
          ItemMerge.near?(view.at, other.at),
          id not in taken,
          do: {id, other}

    Enum.min_by(near, fn {_, other} -> other.uuid end, fn -> nil end)
  end

  def plan(items, epoch, pairs) when is_list(pairs) do
    pairs = Enum.take(pairs, 33)

    with true <- items.epoch == epoch,
         true <- length(pairs) in 1..32,
         ids = Enum.flat_map(pairs, fn %{a: {a, _}, b: {b, _}} -> [a, b] end),
         true <- length(ids) == length(Enum.uniq(ids)) do
      Enum.reduce_while(pairs, {:ok, items, []}, fn pair, {:ok, current, changes} ->
        case merge(current, pair) do
          {:ok, next, change} -> {:cont, {:ok, next, [change | changes]}}
          error -> {:halt, error}
        end
      end)
      |> case do
        {:ok, next, changes} -> {:ok, next, Enum.reverse(changes)}
        error -> error
      end
    else
      _ -> {:error, :invalid_item_merges}
    end
  rescue
    _ -> {:error, :invalid_item_merges}
  end

  def plan(_, _, _), do: {:error, :invalid_item_merges}

  defp merge(items, %{a: {a, ar}, b: {b, br}}) do
    with %{kind: :item, revision: ^ar} = left <- items.entries[a],
         %{kind: :item, revision: ^br} = right <- items.entries[b],
         true <- ItemMerge.near?(point(left), point(right)),
         {:ok, decision} <- ItemMerge.pair(input(items, left), input(items, right)) do
      {rid, recipient, did, donor} =
        if decision.recipient == :a, do: {a, left, b, right}, else: {b, right, a, left}

      with {:ok, next, {epoch, ^rid, revision}} <-
             Store.replace(items, items.epoch, rid, recipient.revision, decision.stack),
           {:ok, next, [recipient_handle]} <-
             Store.advance(
               next,
               Grid.region_key(Grid.chunk_key(recipient.entity.x, recipient.entity.z)),
               epoch,
               [
                 %{
                   id: rid,
                   revision: revision,
                   position: point(recipient),
                   motion: decision.motion
                 }
               ]
             ),
           {:ok, next, donor_handle} <- donor(next, did, donor.revision, decision.donor_stack) do
        {:ok, next,
         %{
           recipient: recipient_handle,
           donor: donor_handle,
           removed: if(donor_handle == nil, do: did)
         }}
      end
    else
      nil -> {:error, :stale_item}
      false -> {:error, :items_not_near}
      %{revision: _} -> {:error, :stale_item}
      error -> error
    end
  end

  @doc """
  Merge an item handed over by a neighbouring owner into its `target` here
  (VMC-077h), as vanilla merges two items: `:error` when the target is gone,
  moved away or no longer takes the whole donor.
  """
  def absorb(items, key, target, %{kind: :item, x: x, y: y, z: z, stack: stack} = donor) do
    motion = Map.get(donor, :motion, %ItemMotionState{no_gravity: true})
    input = %{stack: stack, motion: motion, target: nil, alive: true}

    with {:ok, {epoch, id, revision}} <- Store.find(items, target),
         %{kind: :item} = entry <- items.entries[id],
         true <- ItemMerge.near?(point(entry), {x, y, z}),
         {:ok, %{recipient: :b, donor_stack: nil} = decision} <-
           ItemMerge.pair(input, input(items, entry)),
         {:ok, next, {^epoch, ^id, revision}} <-
           Store.replace(items, epoch, id, revision, decision.stack),
         {:ok, next, _} <-
           Store.advance(next, key, epoch, [
             %{id: id, revision: revision, position: point(entry), motion: decision.motion}
           ]) do
      {:ok, next}
    else
      _ -> :error
    end
  rescue
    _ -> :error
  end

  def absorb(_, _, _, _), do: :error

  defp donor(items, id, revision, nil) do
    with {:ok, next} <- Store.remove(items, items.epoch, id, revision), do: {:ok, next, nil}
  end

  defp donor(items, id, revision, stack),
    do: Store.replace(items, items.epoch, id, revision, stack)

  # Persisted item records currently have no exclusive pickup target. Targeted
  # lifecycle support must retain that authority before entering this planner.
  # A resting item's counters as of now (VMC-081l).
  defp input(items, entry) do
    entry = Store.settled(items, entry)

    %{
      stack: entry.stack,
      motion: Map.get(entry, :motion, %ItemMotionState{no_gravity: entry.no_gravity}),
      target: nil,
      alive: true
    }
  end

  defp point(entry), do: {entry.entity.x, entry.entity.y, entry.entity.z}
end
