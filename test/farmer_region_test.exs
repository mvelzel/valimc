defmodule Valimc.FarmerRegionTest do
  @moduledoc """
  A farmer in its section's owner (VMC-043n2) with its field and composter
  over the section line: it breaks the ripe crops, takes up what they drop,
  sows again and feeds the composter, each a change of the group's blocks.
  What it does when is the `village` stage's.
  """
  use ExUnit.Case, async: false
  alias Valimc.Blocks.Composter
  alias Valimc.Data.Blocks
  alias Valimc.Entity.{Body, Store}
  alias Valimc.Protocol.ItemStack
  alias Valimc.{TestBlocks, TestScope, TestWait, TestWorld}
  alias Valimc.World.{Clock, Region}

  setup do
    nonce = System.unique_integer([:positive])
    a = {126_500 + rem(nonce, 1_111) * 3, 2370}
    b = {elem(a, 0) + 1, 2370}
    base = Path.join(System.tmp_dir!(), "valimc-farmer-#{nonce}")
    day = Clock.snapshot().clocks["minecraft:overworld"].total_ticks

    TestScope.isolate([a, b],
      world_path: base,
      item_simulation: true,
      region_ticks: :manual,
      regionizer: false,
      random_tick_speed: 0
    )

    File.mkdir_p!(base)
    {ax, az} = a
    {edge, z0} = {ax * 128 + 128, az * 128 + 64}

    # Walls keep the farmer by its field.
    floor = for x <- (edge - 5)..(edge + 5), z <- (z0 - 5)..(z0 + 5), do: {x, 63, z}

    walls =
      for {x, _, z} <- floor,
          abs(x - edge) == 5 or abs(z - z0) == 5,
          y <- 64..66,
          do: {x, y, z}

    field = for x <- edge..(edge + 1), z <- (z0 - 1)..(z0 + 1), do: {x, 64, z}
    composter = {edge + 3, 64, z0}

    cells =
      Map.new(floor ++ walls, &{&1, Blocks.default_state("stone")})
      |> Map.merge(Map.new(field, fn {x, _, z} -> {{x, 63, z}, farmland()} end))
      |> Map.merge(Map.new(field, &{&1, wheat(7)}))
      |> Map.put(composter, Composter.state(0))

    {ours, theirs} = Enum.split_with(cells, fn {{x, _, _}, _} -> x < edge end)

    for {key, cells} <- [{a, ours}, {b, theirs}] do
      Valimc.TestDisk.write(base, key, :items, %{records: []})
      Valimc.TestDisk.write(base, key, :blocks, Map.new(cells))
    end

    {:ok, {pa, _} = owner} = TestWorld.item_owner(a)
    {:ok, {pb, _}} = TestWorld.item_owner(b)

    on_exit(fn ->
      :ok = Clock.configure({"minecraft:overworld", :ticks, day})
      for key <- [a, b], {pid, _} <- TestWorld.registered(key), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    {:ok, [_]} = Region.hand_over(pb, pa)
    TestWait.until(fn -> match?({pid, _, _} when pid == pa, TestWorld.lookup(b)) end)
    TestScope.simulate(owner, a)
    TestScope.simulate(owner, b)
    :ok = Clock.configure({"minecraft:overworld", :ticks, 2_000})
    %{owner: owner, edge: edge, z: z0, field: field, composter: composter}
  end

  defp farmland, do: Blocks.state("farmland", %{"moisture" => "7"})
  defp wheat(age), do: Blocks.state("wheat", %{"age" => "#{age}"})

  test "a farmer harvests, sows and composts over the section line", ctx do
    {:ok, body} = Body.new("minecraft:villager")
    # More seeds than it keeps to sow, for the composter.
    seeds = [ItemStack.new("wheat_seeds", 64) | List.duplicate(nil, 7)]
    data = %{body.data | profession: "minecraft:farmer", xp: 1, inventory: seeds}
    at = {ctx.edge - 1.5, 64.0, ctx.z + 0.5}
    record = Store.body_record(%{body | data: data}, <<31::128>>, at)
    :ok = Region.drop_items(ctx.owner, [record])

    # Each may pass between two looks at the others, so what was seen is kept.
    ripe = wheat(7)
    young = for age <- 0..6, do: wheat(age)

    TestWait.until(
      fn ->
        {:ok, _} = Region.step(ctx.owner, 5)
        field = Enum.map(ctx.field, &TestBlocks.get/1)
        if Enum.any?(field, &(&1 in young)), do: Process.put(:sown, true)
        composted? = Composter.level(TestBlocks.get(ctx.composter)) > 0
        if composted?, do: Process.put(:composted, true)
        (ripe not in field and Process.get(:sown)) && Process.get(:composted)
      end,
      50_000
    )

    for {x, _, z} <- ctx.field, do: assert(TestBlocks.get({x, 63, z}) == farmland())
  end

  test "a mob takes an item in the tick it crosses the section line", ctx do
    {:ok, body} = Body.new("minecraft:villager")
    z = ctx.z + 3.5
    body = %{body | velocity: {0.6, 0.0, 0.0}}
    record = Store.body_record(body, <<32::128>>, {ctx.edge - 0.05, 64.0, z})
    motion = %Valimc.Entity.ItemMotionState{pickup_delay: 0}
    seeds = ItemStack.new("wheat_seeds", 3)
    item = %{uuid: <<33::128>>, x: ctx.edge - 0.5, y: 64.0, z: z, stack: seeds, motion: motion}
    :ok = Region.drop_items(ctx.owner, [item, record])
    {:ok, _} = Region.step(ctx.owner, 1)

    {pid, _} = ctx.owner
    here = Valimc.TestRegion.section(pid).entities.store.entries
    there = Valimc.TestRegion.section(pid, {div(ctx.edge, 128), 2370}).entities.store.entries
    assert here == %{}
    assert [%{kind: :mob} = villager] = Map.values(there)
    assert seeds in Valimc.TestBodies.body(villager).data.inventory
  end
end
