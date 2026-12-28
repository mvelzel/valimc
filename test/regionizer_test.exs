defmodule Valimc.RegionizerTest do
  @moduledoc """
  The regionizer (VMC-077j2): loaded sections beside each other share
  a group process, others do not, and a group splits once
  enough of its sections unloaded and the rest fell apart.
  """
  use ExUnit.Case, async: true
  alias Valimc.Data.Blocks, as: BlockRegistry
  alias Valimc.TestScope
  alias Valimc.World.{Region, Regionizer}

  setup do
    nonce = System.unique_integer([:positive])
    # A row of sections, spaced so tests of other worlds stay out of reach.
    origin = {120_000 + rem(nonce, 1_000) * 40, 2100}
    base = Path.join(System.tmp_dir!(), "valimc-regionizer-#{nonce}")
    keys = for dx <- 0..12, do: {elem(origin, 0) + dx, 2100}
    TestScope.isolate(keys, world_path: base, region_ticks: :manual)

    on_exit(fn ->
      for key <- keys,
          {pid, _} <- Valimc.TestWorld.registered(key),
          do: TestScope.kill(pid)

      File.rm_rf(base)
    end)

    %{origin: origin, base: base}
  end

  defp at({x, z}, dx), do: {x + dx, z}

  # The group of `key`, or nil while its route changes.
  defp group(key) do
    case Valimc.TestWorld.owner(key) do
      {:ok, {pid, _}} -> pid
      {:error, {:retry, _}} -> nil
    end
  end

  defp same_group?(a, b), do: same(group(a), group(b), true)
  defp separate?(a, b), do: same(group(a), group(b), false)

  defp same(nil, _, _), do: false
  defp same(_, nil, _), do: false
  defp same(a, b, equal), do: a == b == equal

  test "sections beside each other share a group; farther ones do not", ctx do
    {:ok, _} = Valimc.TestWorld.owner(at(ctx.origin, 0))
    {:ok, _} = Valimc.TestWorld.owner(at(ctx.origin, 1))
    {:ok, _} = Valimc.TestWorld.owner(at(ctx.origin, 3))
    :ok = Regionizer.settle(:overworld)
    assert same_group?(at(ctx.origin, 0), at(ctx.origin, 1))
    assert separate?(at(ctx.origin, 0), at(ctx.origin, 3))

    # A section between them brings both groups into one; their state comes along.
    stone = BlockRegistry.default_state("stone")
    {x, z} = at(ctx.origin, 3)
    position = {x * 128 + 3, 70, z * 128 + 3}
    {:ok, owner} = Valimc.TestWorld.owner(at(ctx.origin, 3))
    {:ok, observed} = Region.observe_blocks(owner, [position])
    {:ok, _} = Region.set_blocks(owner, observed.fence, %{position => stone})
    # Section 2 brings two groups into the largest, one after the other.
    {:ok, _} = Valimc.TestWorld.owner(at(ctx.origin, 2))
    :ok = Regionizer.settle(:overworld)
    assert same_group?(at(ctx.origin, 0), at(ctx.origin, 3))

    assert Region.sections(group(at(ctx.origin, 0))) ==
             Enum.sort(for dx <- [0, 1, 2, 3], do: at(ctx.origin, dx))

    assert Valimc.TestBlocks.get(position) == stone

    groups = Regionizer.groups(:overworld)
    assert Enum.count(groups, fn {_, keys} -> at(ctx.origin, 0) in keys end) == 1
  end

  test "a group whose bridge unloads splits into its pieces", ctx do
    TestScope.isolate(
      for(dx <- 0..12, do: at(ctx.origin, dx)),
      region_ticks: :timer,
      region_unload_delay_ms: 0
    )

    ends = [at(ctx.origin, 0), at(ctx.origin, 2)]
    bridge = at(ctx.origin, 1)

    # The ends stay wanted; the bridge until the group has formed.
    for key <- ends do
      {:ok, owner} = Valimc.TestWorld.owner(key)
      TestScope.simulate(owner, key)
    end

    {:ok, held} = Valimc.TestWorld.owner(bridge)
    TestScope.simulate(held, bridge)
    :ok = Regionizer.settle(:overworld)
    assert same_group?(hd(ends), List.last(ends))
    {:ok, owner} = Valimc.TestWorld.owner(bridge)
    Region.ticket(owner, bridge, :forced, [])

    # The bridge unloads on its group's tick; the regionizer splits the group
    # when it handles that report.
    assert Valimc.TestWait.until(
             fn ->
               not Enum.any?(Regionizer.groups(:overworld), fn {_, keys} -> bridge in keys end)
             end,
             30_000
           )

    assert separate?(hd(ends), List.last(ends))
  end

  test "sections due at once unload over several ticks", ctx do
    keys = for dx <- 0..4, do: at(ctx.origin, dx)

    TestScope.isolate(keys,
      region_ticks: :timer,
      region_unload_delay_ms: 0,
      region_unload_ms: 0
    )

    for key <- keys do
      {:ok, owner} = Valimc.TestWorld.owner(key)
      TestScope.simulate(owner, key)
    end

    :ok = Regionizer.settle(:overworld)
    {:ok, {pid, _}} = Valimc.TestWorld.owner(List.last(keys))
    assert Region.sections(pid) == keys

    # Its sections after each message it handled.
    test = self()

    :ok =
      :sys.install(
        pid,
        {fn
           nil, {:noreply, state}, _ ->
             send(test, {:sections, map_size(state.sections)})
             nil

           nil, _, _ ->
             nil
         end, nil}
      )

    for key <- keys do
      {:ok, owner} = Valimc.TestWorld.owner(key)
      Region.ticket(owner, key, :forced, [])
    end

    counts =
      Stream.repeatedly(fn ->
        assert_receive {:sections, count}, 30_000
        count
      end)

    assert [5 | Enum.take_while(counts, &(&1 > 1))] |> Enum.dedup() == [5, 4, 3, 2]
  end

  # A busy group's hand-over that did not answer in time still happened: it
  # holds sections the regionizer has in another group, and hands both over.
  test "a merge that moves a third group's sections goes on without it", ctx do
    [left, middle, right] = for dx <- 0..2, do: at(ctx.origin, dx)
    TestScope.isolate(middle, regionizer: false)
    # The regionizer asks whether the section that loaded is still routed.
    {:ok, _} = Valimc.TestWorld.owner(middle)
    [large, busy, empty] = for _ <- 1..3, do: spawn_link(fn -> hand_over([right, middle]) end)
    compat = {ctx.base, :manual}

    state =
      Enum.reduce(
        [{left, large}, {at(ctx.origin, -1), large}, {right, busy}, {middle, empty}],
        %{dimension: :overworld, sections: %{}, groups: %{}},
        fn {key, pid}, state ->
          {:noreply, state} = Regionizer.handle_cast({:adopted, key, pid, compat}, state)
          state
        end
      )

    {:noreply, state} = Regionizer.handle_cast({:loaded, middle, empty, compat}, state)
    assert Map.keys(state.groups) == [large]
    assert state.groups[large].keys == MapSet.new([at(ctx.origin, -1), left, middle, right])
  end

  defp hand_over(keys) do
    receive do
      {:"$gen_call", from, {:hand_over, _target, :all}} -> GenServer.reply(from, {:ok, keys})
    end

    hand_over(keys)
  end

  # The final VMC-077 client run: one tick unloads a bridge and a section of
  # the piece that splits off; the split, decided on the first report, names
  # the second section too.
  test "a split decided before a second unload's report still splits", ctx do
    TestScope.isolate(
      for(dx <- 0..12, do: at(ctx.origin, dx)),
      region_ticks: :timer,
      region_unload_delay_ms: 0
    )

    kept = for dx <- [0, 1, 2, 4], do: at(ctx.origin, dx)
    [bridge, far] = [at(ctx.origin, 3), at(ctx.origin, 5)]

    for key <- kept ++ [bridge, far] do
      {:ok, owner} = Valimc.TestWorld.owner(key)
      TestScope.simulate(owner, key)
    end

    :ok = Regionizer.settle(:overworld)
    assert same_group?(hd(kept), List.last(kept))
    # Hold the regionizer while both go, so it reads the bridge's report first.
    regionizer = GenServer.whereis({:via, Registry, {Valimc.Regionizers, :overworld}})
    :sys.suspend(regionizer)

    try do
      # Both go on the group's next tick, in key order: the bridge first. A
      # section leaves the group's list once its report is sent.
      {:ok, {pid, _}} = Valimc.TestWorld.owner(bridge)

      for key <- [bridge, far] do
        {:ok, owner} = Valimc.TestWorld.owner(key)
        Region.ticket(owner, key, :forced, [])
      end

      assert Valimc.TestWait.until(
               fn ->
                 sections = Region.sections(pid)
                 bridge not in sections and far not in sections
               end,
               30_000
             )
    after
      :sys.resume(regionizer)
    end

    :ok = Regionizer.settle(:overworld)
    assert separate?(at(ctx.origin, 0), at(ctx.origin, 4))
    assert same_group?(at(ctx.origin, 0), at(ctx.origin, 2))

    # Every group the regionizer knows holds exactly what it says, nothing
    # unloaded among them.
    for {pid, keys} <- Regionizer.groups(:overworld), Enum.any?(keys, &(&1 in kept)) do
      assert Enum.sort(keys) == Region.sections(pid)
      refute bridge in keys or far in keys
    end

    # Exactly two groups hold this test's sections: the split made one more.
    ours =
      for {_, keys} <- Regionizer.groups(:overworld), Enum.any?(keys, &(&1 in kept)), do: keys

    assert Enum.sort(Enum.map(ours, &Enum.sort/1)) == [Enum.take(kept, 3), [List.last(kept)]]
  end

  test "a section gone before its load report is read joins no groups", ctx do
    TestScope.isolate(
      for(dx <- 0..12, do: at(ctx.origin, dx)),
      region_ticks: :timer,
      region_unload_delay_ms: 0
    )

    ends = [at(ctx.origin, 0), at(ctx.origin, 2)]
    bridge = at(ctx.origin, 1)

    for key <- ends do
      {:ok, owner} = Valimc.TestWorld.owner(key)
      TestScope.simulate(owner, key)
    end

    :ok = Regionizer.settle(:overworld)
    regionizer = GenServer.whereis({:via, Registry, {Valimc.Regionizers, :overworld}})
    :sys.suspend(regionizer)

    # Wanted by nobody: it loads and unloads before the regionizer reads of
    # it. Its group reports the unload and, with nothing left, asks to
    # retire: the regionizer, which alone retires groups, stops it.
    {:ok, {group, _}} = Valimc.TestWorld.owner(bridge)
    monitor = Process.monitor(group)

    try do
      Valimc.TestWait.until(fn -> Valimc.TestWorld.lookup(bridge) == nil end)
    after
      :sys.resume(regionizer)
    end

    assert_receive {:DOWN, ^monitor, :process, ^group, _}, 30_000

    :ok = Regionizer.settle(:overworld)
    assert separate?(hd(ends), List.last(ends))
    refute Enum.any?(Regionizer.groups(:overworld), fn {_, keys} -> bridge in keys end)
  end
end
