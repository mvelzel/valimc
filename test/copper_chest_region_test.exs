defmodule Valimc.CopperChestRegionTest do
  @moduledoc """
  Copper chests in region owners (VMC-032c4): placement and joining with the
  least oxidized half, the chest entry and menu, weathering by random ticks
  (not while open), scraping with an axe and waxing with honeycomb, each
  keeping the entry and its contents for both halves, and the chunk listing
  them as chests.
  """
  use ExUnit.Case, async: true
  alias Valimc.Blocks.Chest
  alias Valimc.Data.Blocks, as: Registry
  alias Valimc.Protocol.ItemStack
  alias Valimc.TestScope
  alias Valimc.World.{BlockBatch, Containers, Region}

  setup do
    nonce = System.unique_integer([:positive])
    a = {91_000 + rem(nonce, 3_333) * 3, 2530}
    base = Path.join(System.tmp_dir!(), "valimc-copper-chest-#{nonce}")

    TestScope.isolate([a],
      world_path: base,
      region_ticks: :manual,
      region_commit_ms: 600_000,
      regionizer: false,
      random_tick_speed: 0
    )

    on_exit(fn ->
      for {pid, _} <- Valimc.TestWorld.registered(a), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    {:ok, {pa, _} = oa} = Valimc.TestWorld.item_owner(a)
    {rx, rz} = a
    %{a: a, oa: oa, pa: pa, base: base, x: rx * 128, z: rz * 128}
  end

  defp entry(owner, at), do: Valimc.TestRegion.section(owner).containers.entries[at]

  defp fill(owner, at, slots) do
    Valimc.TestRegion.replace_section(owner, fn resource ->
      entry = resource.containers.entries[at]
      {:ok, containers, _} = Containers.replace(resource.containers, at, entry.revision, slots)
      %{resource | containers: containers}
    end)
  end

  defp place(owner, item_name, target, yaw, secondary \\ false) do
    item = Valimc.Protocol.Data.item(item_name)

    request = %{
      position: target,
      face: 1,
      cursor: {0.5, 1.0, 0.5},
      yaw: yaw,
      pitch: 45.0,
      secondary: secondary
    }

    {:ok, %{values: values}} = Valimc.Blocks.Placement.target(item, 0, request)
    {:ok, writes} = Region.placement(owner, item, values, target)
    {:ok, observed} = Region.observe_blocks(owner, [target])
    {:ok, batch} = BlockBatch.prepare(Map.new(writes))

    {:ok, _} =
      Region.place_block(owner, observed.fence, batch, Valimc.TestRegion.grant_expires())

    Map.new(writes)
  end

  defp grant(kind, {x, y, z}, extra \\ %{}) do
    Map.merge(
      %{
        kind: kind,
        mode: :survival,
        eye: {x + 0.5, y + 1.6, z + 2.5},
        expires: Valimc.TestRegion.grant_expires(),
        hand: :main,
        secondary: false,
        main: false,
        off: false
      },
      extra
    )
  end

  defp slots(stack), do: put_elem(Tuple.duplicate(nil, 27), 4, stack)

  defp pair(ctx, left_name, right_name, dz \\ 0) do
    left = {ctx.x + 20, 64, ctx.z + 20 + dz}
    {x, y, z} = left
    right = {x + 1, y, z}
    place(ctx.oa, left_name, left, 0.0)
    place(ctx.oa, right_name, right, 0.0)
    {left, right}
  end

  test "copper chests place, own chest entries and join as the least oxidized block", ctx do
    {left, right} = pair(ctx, "exposed_copper_chest", "copper_chest")
    l = Valimc.TestBlocks.get(left)
    r = Valimc.TestBlocks.get(right)
    # The new half takes the less oxidized block of the two
    # (`getLeastOxidizedChestOfConnectedBlocks`), and the old one becomes it by its shape update.
    assert {Chest.block_name(l), Chest.part(l)} == {"copper_chest", "left"}
    assert {Chest.block_name(r), Chest.part(r)} == {"copper_chest", "right"}
    assert %{rows: 3} = entry(ctx.oa, left)
    assert %{rows: 3} = entry(ctx.oa, right)

    {:chest, _, view} = Region.menu(ctx.oa, self(), right, grant(:open, right))
    assert view.rows == 6 and tuple_size(view.slots) == 54

    # A waxed half next to an unwaxed one joins unwaxed, the less oxidized block.
    {a, b} = pair(ctx, "weathered_copper_chest", "waxed_exposed_copper_chest", 4)
    assert Chest.block_name(Valimc.TestBlocks.get(a)) == "exposed_copper_chest"
    assert Chest.block_name(Valimc.TestBlocks.get(b)) == "exposed_copper_chest"

    # An ordinary chest beside a copper chest stays single.
    {c, d} = pair(ctx, "chest", "copper_chest", 8)
    assert Chest.part(Valimc.TestBlocks.get(c)) == "single"
    assert Chest.part(Valimc.TestBlocks.get(d)) == "single"

    # Chunks list copper chests as chest block entities, so a reconnect shows them.
    {cx, cz} = {div(elem(left, 0), 16), div(elem(left, 2), 16)}
    [count | _] = Valimc.Blocks.ChestBlockEntity.chunk_entries({cx, cz}, %{left => l, right => r})
    assert IO.iodata_to_binary(count) == <<2>>
  end

  test "an axe scrapes and honeycomb waxes both halves, keeping the entries and contents", ctx do
    {left, right} = pair(ctx, "weathered_copper_chest", "weathered_copper_chest")
    fill(ctx.oa, left, slots(ItemStack.new("diamond", 5)))
    fill(ctx.oa, right, slots(ItemStack.new("emerald", 7)))
    axe = Valimc.Blocks.Transformers.tool(ItemStack.new("iron_axe", 1))
    {:ok, index} = Region.bucket(ctx.oa, {:transform, left, axe, 2})
    assert Valimc.Blocks.Transformers.entry(axe, index - 1).type == "copper_chest"

    for at <- [left, right] do
      assert Chest.block_name(Valimc.TestBlocks.get(at)) == "exposed_copper_chest"
    end

    assert elem(entry(ctx.oa, left).slots, 4) == ItemStack.new("diamond", 5)
    assert elem(entry(ctx.oa, right).slots, 4) == ItemStack.new("emerald", 7)

    assert {:ok, [^right, ^left]} = Region.wax(ctx.oa, right)

    for at <- [left, right] do
      assert Chest.block_name(Valimc.TestBlocks.get(at)) == "waxed_exposed_copper_chest"
    end

    # Waxed copper takes no more wax; an axe takes it off.
    assert {:ok, []} = Region.wax(ctx.oa, left)
    {:ok, index} = Region.bucket(ctx.oa, {:transform, left, axe, 2})
    assert Valimc.Blocks.Transformers.entry(axe, index - 1).sound == "minecraft:item.axe.wax_off"
    assert Chest.block_name(Valimc.TestBlocks.get(right)) == "exposed_copper_chest"
    assert elem(entry(ctx.oa, left).slots, 4) == ItemStack.new("diamond", 5)
    assert elem(entry(ctx.oa, right).slots, 4) == ItemStack.new("emerald", 7)

    # An open view survives the change.
    ref = make_ref()

    {:chest, _, _} =
      Region.menu(ctx.oa, self(), left, grant(:subscribe, left, %{menu: :chest, view_ref: ref}))

    assert {:ok, [_, _]} = Region.wax(ctx.oa, left)
    refute_receive {:event, {:container_closed, _, ^ref}}
    assert Valimc.TestRegion.section(ctx.oa).container_viewers.views[self()].ref == ref

    # Contents survive a restart.
    :ok = Region.flush(ctx.pa)
    TestScope.kill(ctx.pa)
    {:ok, oa} = Valimc.TestWorld.item_owner(ctx.a)
    assert Chest.block_name(Valimc.TestBlocks.get(left)) == "waxed_exposed_copper_chest"
    assert elem(entry(oa, left).slots, 4) == ItemStack.new("diamond", 5)
  end
end

defmodule Valimc.CopperChestWeatheringTest do
  @moduledoc "Copper chests weathering by random ticks in play (VMC-032c4), not while open."
  use ExUnit.Case, async: true
  alias Valimc.Blocks.Chest
  alias Valimc.Data.Blocks, as: Registry
  alias Valimc.Protocol.ItemStack
  alias Valimc.TestScope
  alias Valimc.World.{Containers, Region}

  setup do
    nonce = System.unique_integer([:positive])
    key = {92_000 + rem(nonce, 3_333) * 3, 2560}
    base = Path.join(System.tmp_dir!(), "valimc-copper-weathering-#{nonce}")
    TestScope.isolate(key, world_path: base, region_ticks: :manual, random_tick_speed: 4096)

    on_exit(fn ->
      for {pid, _} <- Valimc.TestWorld.registered(key), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    {:ok, owner} = Valimc.TestWorld.owner(key)
    TestScope.simulate(owner, key)
    {rx, rz} = key
    %{owner: owner, x: rx * 128, z: rz * 128}
  end

  test "an unaffected chest weathers with its contents; an open one does not", ctx do
    single = Registry.state("copper_chest", %{"type" => "single", "facing" => "north"})
    lone = {ctx.x + 40, 64, ctx.z + 40}
    open = {ctx.x + 80, 64, ctx.z + 80}
    {:ok, observed} = Region.observe_blocks(ctx.owner, [lone, open])
    {:ok, _} = Region.set_blocks(ctx.owner, observed.fence, %{lone => single, open => single})

    Valimc.TestRegion.replace_section(ctx.owner, fn resource ->
      entry = resource.containers.entries[lone]
      stacks = put_elem(Tuple.duplicate(nil, 27), 0, ItemStack.new("gold_ingot", 9))
      {:ok, containers, _} = Containers.replace(resource.containers, lone, entry.revision, stacks)
      %{resource | containers: containers}
    end)

    {x, y, z} = open

    grant = %{
      kind: :subscribe,
      mode: :spectator,
      eye: {x + 0.5, y + 1.6, z + 2.5},
      expires: Valimc.TestRegion.grant_expires(),
      hand: :main,
      secondary: false,
      main: false,
      off: false,
      menu: :chest,
      view_ref: make_ref()
    }

    {:chest, _, _} = Region.menu(ctx.owner, self(), open, grant)
    {:ok, _} = Region.step(ctx.owner, 400)

    weathered = Valimc.TestBlocks.get(lone)
    assert Chest.block_name(weathered) != "copper_chest"
    assert Chest.part(weathered) == "single"
    entry = Valimc.TestRegion.section(ctx.owner).containers.entries[lone]
    assert elem(entry.slots, 0) == ItemStack.new("gold_ingot", 9)
    assert Valimc.TestBlocks.get(open) == single
  end
end
