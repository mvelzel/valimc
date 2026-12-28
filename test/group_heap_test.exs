defmodule Valimc.GroupHeapTest do
  use ExUnit.Case, async: true
  alias Valimc.World.GroupHeap

  @words 20_000

  # How many full collections a process has that holds `held` binaries of 1,000
  # words and makes `rounds` small lists, each half its heap.
  defp full_collections(held, rounds, follow) do
    test = self()

    pid =
      spawn_link(fn ->
        limit = GroupHeap.follow(false, @words)
        kept = for i <- 1..held//1, do: :binary.copy(<<i::64>>, 1_000)
        receive do: (:start -> :ok)

        Enum.reduce(1..rounds, limit, fn _, limit ->
          Enum.to_list(1..div(@words, 4))
          if follow, do: GroupHeap.follow(limit, @words), else: limit
        end)

        send(test, {:done, length(kept)})
      end)

    :erlang.trace(pid, true, [:garbage_collection])
    send(pid, :start)
    assert_receive {:done, ^held}, 10_000
    count(pid, 0)
  end

  defp count(pid, n) do
    receive do
      {:trace, ^pid, :gc_major_start, _} -> count(pid, n + 1)
      {:trace, ^pid, _, _} -> count(pid, n)
    after
      0 -> n
    end
  end

  test "one that holds more binaries than its least limit is not collected whole each time" do
    follows = full_collections(100, 400, true)
    assert full_collections(100, 400, false) > 3 * follows
    # No more than one that holds next to none.
    assert_in_delta follows, full_collections(1, 400, true), 3
  end

  test "a group without players has the VM's own sizes again" do
    sizes = fn ->
      {_, gc} = Process.info(self(), :garbage_collection)
      Keyword.take(gc, [:min_heap_size, :min_bin_vheap_size, :fullsweep_after])
    end

    Task.async(fn ->
      before = sizes.()
      assert GroupHeap.follow(false, @words) == @words
      assert sizes.()[:min_heap_size] >= @words
      assert GroupHeap.follow(@words, nil) == false
      assert Enum.sort(sizes.()) == Enum.sort(before)
    end)
    |> Task.await()
  end
end
