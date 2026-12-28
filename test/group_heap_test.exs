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
      last = GroupHeap.follow(false, @words)
      assert sizes.()[:min_heap_size] in @words..(2 * @words)
      last = GroupHeap.follow(last, 4 * @words)
      assert sizes.()[:min_heap_size] >= 4 * @words
      assert GroupHeap.follow(last, nil) == false
      assert Enum.sort(sizes.()) == Enum.sort(before)
    end)
    |> Task.await()
  end

  test "a group collects while enough mobs turn elsewhere" do
    collections = fn mobs ->
      Task.async(fn ->
        count = fn -> elem(Process.info(self(), :garbage_collection), 1)[:minor_gcs] end
        GroupHeap.follow(false, 5 * @words)
        # The first one after its sizes changed is a full one.
        :erlang.garbage_collect(self(), type: :minor)
        before = count.()
        GroupHeap.collect(mobs)
        count.() - before
      end)
      |> Task.await()
    end

    assert collections.(5_000) == 1
    assert collections.(10) == 0
  end

  test "each player has its share of the heap, up to a most" do
    assert GroupHeap.words(0, 8_000_000) == nil
    assert GroupHeap.words(3, nil) == nil

    assert for(n <- [1, 2, 3, 4, 5, 200], do: GroupHeap.words(n, 8_000_000)) ==
             for(n <- [1, 2, 4, 4, 8, 8], do: n * 1_000_000)

    assert GroupHeap.words(200, 6_000_000) == 6_000_000
  end
end
