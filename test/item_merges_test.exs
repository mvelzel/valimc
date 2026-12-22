defmodule Valimc.ItemMergesTest do
  @moduledoc "The search for items that merge, against every pair of them."
  use ExUnit.Case, async: true
  alias Valimc.Entity.{ItemMerge, ItemMerges, ItemMotionState, Store}
  alias Valimc.Protocol.ItemStack

  defp store(count, span, seed) do
    :rand.seed(:exsss, seed)
    motion = %ItemMotionState{velocity: {0.0, 0.0, 0.0}, no_gravity: true, on_ground: true}

    records =
      for i <- 1..count do
        delay = if rem(i, 11) == 0, do: 32_767, else: 0

        %{
          uuid: <<:rand.uniform(1_000_000)::64, i::64>>,
          stack: ItemStack.new(Enum.random(~w(stone dirt ender_pearl)), Enum.random([1, 9, 16])),
          x: :rand.uniform() * span,
          y: 64.0 + Enum.random([0.0, 0.2, 0.5]),
          z: :rand.uniform() * span,
          motion: %{motion | pickup_delay: delay}
        }
      end

    {:ok, store} = Store.restore({0, 0}, records)
    store
  end

  # Each open item in uuid order takes the first after it that it can.
  defp every_pair(store) do
    items =
      for {id, %{kind: :item, merge_open: true} = view} <- store.views, do: {id, view}

    {pairs, _} =
      items
      |> Enum.sort_by(fn {_, view} -> view.uuid end)
      |> then(fn sorted ->
        Enum.reduce(sorted, {[], MapSet.new()}, fn {id, a}, {pairs, taken} ->
          other =
            Enum.find(sorted, fn {other, b} ->
              b.uuid > a.uuid and other not in taken and id not in taken and
                a.merge_key == b.merge_key and a.count + b.count <= a.merge_max and
                ItemMerge.near?(a.at, b.at)
            end)

          if other,
            do: {[{id, elem(other, 0)} | pairs], MapSet.put(taken, elem(other, 0))},
            else: {pairs, taken}
        end)
      end)

    pairs |> Enum.reverse() |> Enum.take(32)
  end

  test "the search by block finds the pairs a search of every pair finds" do
    for {count, span, n} <- [{60, 6, 1}, {200, 12, 2}, {200, 3, 3}, {300, 128, 4}] do
      store = store(count, span, {n, 2, 3})
      found = for %{a: {a, _}, b: {b, _}} <- ItemMerges.candidates(store), do: {a, b}
      assert found == every_pair(store)
      assert found != [] or span == 128
    end
  end

  test "passes merge until nothing near is left, and lose no item" do
    store = store(200, 4, {5, 6, 7})
    total = fn store -> Enum.sum(for {_, %{stack: s}} <- store.entries, do: s.count) end

    merged =
      Enum.reduce_while(1..50, store, fn _, store ->
        case ItemMerges.merge_near(store) do
          {store, []} -> {:halt, store}
          {store, changes} when length(changes) <= 32 -> {:cont, store}
        end
      end)

    assert total.(merged) == total.(store)
    assert map_size(merged.entries) < 200
    assert ItemMerges.candidates(merged) == []
  end
end
