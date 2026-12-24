defmodule Valimc.ComposterTest do
  @moduledoc """
  A composter's rules (VMC-043n2): what composts and by which chance, the
  layers, and what hoppers find at each side. The chances are the
  `composter_facts` stage's.
  """
  use ExUnit.Case, async: true
  alias Valimc.Blocks.{Composter, HandUse, ItemTransfer}
  alias Valimc.Protocol.ItemStack

  @wheat ItemStack.new("wheat")

  test "an item composts by its component's chance, and the first layer always comes" do
    assert Composter.chance(@wheat) == 65
    assert Composter.chance(ItemStack.new("wheat_seeds", 5)) == 30
    assert Composter.chance(ItemStack.new("pumpkin_pie")) == 100
    assert Composter.chance(ItemStack.new("stone")) == nil
    assert Composter.chance(nil) == nil

    without = %{@wheat | removed: MapSet.new(["minecraft:compostable"])}
    assert Composter.chance(without) == nil

    assert Composter.fill(Composter.state(0), 30, 99) == {Composter.state(1), 1}
    assert Composter.fill(Composter.state(1), 30, 29) == {Composter.state(2), 1}
    assert Composter.fill(Composter.state(1), 30, 30) == {Composter.state(1), 0}
  end

  test "a hand fills it, ends its use on a full one and empties a ready one" do
    context = %{hand: :main, hungry: false, submerged: false, roll: 99}
    use = fn level, held -> HandUse.use(Composter.state(level), held, context) end

    assert %{to: to, hand: :one, compost: 1} = use.(0, @wheat)
    assert to == Composter.state(1)
    assert %{to: to, hand: :one, compost: 0} = use.(6, @wheat)
    assert to == Composter.state(6)
    assert use.(7, @wheat) == :consume
    assert use.(7, nil) == :pass
    assert use.(3, ItemStack.new("stone")) == :pass
    assert %{to: to, produce: true, compost: nil} = use.(8, @wheat)
    assert to == Composter.state(0)
  end

  test "a container of one item from above and its bone meal below" do
    empty = Composter.container(Composter.state(0))
    assert {%{steps: [{_, _, 1}]} = one, nil, _} = ItemTransfer.add(empty, @wheat, :up)
    assert one.block == Composter.state(1)

    for side <- [:down, :north, :east],
        do: assert({_, @wheat, _} = ItemTransfer.add(empty, @wheat, side))

    stone = ItemStack.new("stone")
    assert {_, ^stone, _} = ItemTransfer.add(empty, stone, :up)

    for level <- [7, 8] do
      full = Composter.container(Composter.state(level))
      assert {_, @wheat, _} = ItemTransfer.add(full, @wheat, :up)
    end
  end
end

defmodule Valimc.ComposterRegionTest do
  @moduledoc """
  Composters in region owners (VMC-043n2): hoppers above and below, droppers
  and crafters, comparators, the tick that makes a full one ready, over a
  section line and through a restart. A farmer's harvest, bone meal and
  composter are the `village` stage's; here its changes go through the
  owner, over a section line too.
  """
  use ExUnit.Case, async: true
  alias Valimc.Blocks.Composter
  alias Valimc.Data.Blocks, as: Registry
  alias Valimc.Protocol.{ItemStack, ItemTypes}
  alias Valimc.{TestBlocks, TestRegion, TestScope, TestWait, TestWorld}
  alias Valimc.World.{Containers, Region}

  # It always adds a layer.
  @pie "pumpkin_pie"

  setup do
    nonce = System.unique_integer([:positive])
    a = {123_000 + rem(nonce, 3_333) * 3, 2350}
    b = {elem(a, 0) + 1, 2350}
    base = Path.join(System.tmp_dir!(), "valimc-composters-#{nonce}")

    TestScope.isolate([a, b],
      world_path: base,
      region_ticks: :manual,
      regionizer: false,
      cooking_simulation: true
    )

    on_exit(fn ->
      for key <- [a, b], {pid, _} <- TestWorld.registered(key), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    {:ok, {pa, _} = oa} = TestWorld.owner(a)
    {:ok, {pb, _} = ob} = TestWorld.owner(b)
    TestScope.simulate(oa, a)
    TestScope.simulate(ob, b)
    {ax, az} = a
    %{a: a, b: b, owner: oa, other: ob, pa: pa, pb: pb, x: ax * 128, z: az * 128}
  end

  defp set(owner, edits) do
    {:ok, observed} = Region.observe_blocks(owner, Map.keys(edits))
    {:ok, _} = Region.set_blocks(owner, observed.fence, edits)
  end

  defp section(owner, key \\ nil), do: TestRegion.section(owner, key)
  defp step(ctx, ticks), do: {:ok, _} = Region.step(ctx.owner, ticks)

  defp hopper(facing), do: Registry.state("hopper", %{"facing" => facing, "enabled" => "true"})
  defp power, do: Registry.default_state("redstone_block")
  defp level(at), do: Composter.level(TestBlocks.get(at))

  defp slots(owner, at, key),
    do: Tuple.to_list(section(owner, key).containers.entries[at].slots)

  defp count(owner, at, name, key \\ nil) do
    id = ItemTypes.id(name)
    Enum.sum(for %{item_id: ^id, count: n} <- slots(owner, at, key), do: n)
  end

  defp items(owner),
    do: for({_, %{kind: :item} = e} <- section(owner).entities.store.entries, do: e)

  defp fill(owner, position, stacks) do
    TestRegion.replace_section(owner, fn section ->
      {:ok, entry} = Containers.observe(section.containers, position)
      size = tuple_size(entry.slots)
      slots = List.to_tuple(Enum.take(stacks ++ List.duplicate(nil, size), size))

      {:ok, containers, _} =
        Containers.replace(section.containers, position, entry.revision, slots)

      %{section | containers: containers}
    end)
  end

  # Ticks until `done`, a few at a time: the block ticks run in a worker.
  defp ticks(ctx, done) do
    TestWait.until(
      fn ->
        step(ctx, 1)
        done.()
      end,
      20_000
    )
  end

  test "a hopper above fills it, it turns ready and the hopper below takes the bone meal", ctx do
    {x, z} = {ctx.x + 20, ctx.z + 20}
    {above, at, below, comparator} = {{x, 66, z}, {x, 65, z}, {x, 64, z}, {x + 1, 65, z}}

    set(ctx.owner, %{
      at => Composter.state(0),
      above => hopper("down"),
      {x + 1, 64, z} => Registry.default_state("stone"),
      comparator =>
        Registry.state("comparator", %{
          "facing" => "west",
          "mode" => "compare",
          "powered" => "false"
        })
    })

    fill(ctx.owner, above, [ItemStack.new("stone"), ItemStack.new(@pie, 9)])
    ticks(ctx, fn -> level(at) == 3 end)
    assert count(ctx.owner, above, @pie) == 6
    ticks(ctx, fn -> section(ctx.owner).comparators[comparator] == 3 end)

    # A full one takes no more, and twenty ticks later it is ready.
    ticks(ctx, fn -> level(at) == 7 end)
    assert count(ctx.owner, above, @pie) == 2
    step(ctx, 10)
    assert level(at) == 7
    ticks(ctx, fn -> level(at) == 8 end)
    ticks(ctx, fn -> section(ctx.owner).comparators[comparator] == 8 end)
    assert count(ctx.owner, above, @pie) == 2

    # The rest starts the next, the stone stays.
    set(ctx.owner, %{below => hopper("down")})
    ticks(ctx, fn -> count(ctx.owner, below, "bone_meal") == 1 end)
    ticks(ctx, fn -> level(at) == 2 end)
    step(ctx, 20)
    assert level(at) == 2
    assert count(ctx.owner, above, "stone") == 1
    assert count(ctx.owner, above, @pie) == 0
    assert count(ctx.owner, below, "bone_meal") == 1
    assert items(ctx.owner) == []
  end

  test "a hopper at its side fills nothing", ctx do
    {x, z} = {ctx.x + 20, ctx.z + 20}
    {at, side} = {{x, 65, z}, {x + 1, 65, z}}
    set(ctx.owner, %{at => Composter.state(0), side => hopper("west")})
    fill(ctx.owner, side, [ItemStack.new(@pie, 2)])
    step(ctx, 20)
    assert level(at) == 0
    assert count(ctx.owner, side, @pie) == 2
  end

  test "a dropper and a crafter put one in from above", ctx do
    {x, z} = {ctx.x + 20, ctx.z + 20}
    {at, dropper, lever} = {{x, 65, z}, {x, 66, z}, {x, 66, z + 1}}

    set(ctx.owner, %{
      at => Composter.state(0),
      dropper => Registry.state("dropper", %{"facing" => "down", "triggered" => "false"})
    })

    fill(ctx.owner, dropper, [ItemStack.new(@pie, 2)])

    fire = fn ->
      set(ctx.owner, %{lever => power()})
      step(ctx, 5)
      set(ctx.owner, %{lever => Registry.default_state("air")})
      step(ctx, 1)
    end

    fire.()
    assert level(at) == 1
    assert count(ctx.owner, dropper, @pie) == 1

    # What a full one does not take stays in the dropper.
    set(ctx.owner, %{at => Composter.state(8)})
    fire.()
    assert level(at) == 8
    assert count(ctx.owner, dropper, @pie) == 1
    assert items(ctx.owner) == []

    # A crafter's hay bale (nine wheat, 85 in a hundred) starts an empty one.
    fill(ctx.owner, dropper, [])

    set(ctx.owner, %{
      at => Composter.state(0),
      dropper =>
        Registry.state("crafter", %{
          "orientation" => "down_east",
          "triggered" => "false",
          "crafting" => "false"
        })
    })

    fill(ctx.owner, dropper, List.duplicate(ItemStack.new("wheat"), 9))
    fire.()
    assert level(at) == 1
    assert items(ctx.owner) == []
  end

  test "a hopper over a section line feeds the one above it", ctx do
    {x, z} = {ctx.x + 128, ctx.z + 9}
    {at, target} = {{x - 1, 66, z}, {x, 65, z}}
    # The hopper above the composter is fed from this side of the line.
    over = {x, 66, z}
    set(ctx.owner, %{at => hopper("east")})
    set(ctx.other, %{target => Composter.state(0), over => hopper("down")})
    fill(ctx.owner, at, [ItemStack.new(@pie, 7)])
    {:ok, [_]} = Region.hand_over(ctx.pb, ctx.pa)
    TestWait.until(fn -> match?({pid, _, _} when pid == ctx.pa, TestWorld.lookup(ctx.b)) end)

    ticks(ctx, fn -> level(target) == 8 end)
    assert count(ctx.owner, at, @pie) == 0
    assert count(ctx.pa, over, @pie, ctx.b) == 0
  end

  test "a full one is ready after a restart", ctx do
    {x, z} = {ctx.x + 20, ctx.z + 20}
    {at, half} = {{x, 65, z}, {x + 2, 65, z}}
    set(ctx.owner, %{at => Composter.state(7), half => Composter.state(4)})
    step(ctx, 3)
    :ok = Region.flush(ctx.pa)
    TestScope.kill(ctx.pa)

    {:ok, owner} = TestWorld.owner(ctx.a)
    TestScope.simulate(owner, ctx.a)
    ctx = %{ctx | owner: owner}
    assert level(at) == 7
    ticks(ctx, fn -> level(at) == 8 end)
    assert level(half) == 4
  end
end
