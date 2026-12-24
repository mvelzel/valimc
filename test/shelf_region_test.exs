defmodule Valimc.ShelfRegionTest do
  @moduledoc """
  Chiseled bookshelves and shelves in region owners (VMC-032c6b): the slot a
  click hits, books in and out with the block's `slot_N_occupied`, a shelf's
  swap with the hand and its update tag, a powered chain's hotbar swap,
  hoppers, comparators and the spill, and contents through a restart.
  """
  use ExUnit.Case, async: true
  alias Valimc.Blocks.{ChiseledBookshelf, Shelf}
  alias Valimc.Data.Blocks, as: Registry
  alias Valimc.Protocol.ItemStack
  alias Valimc.TestScope
  alias Valimc.World.{Containers, Region}

  setup do
    nonce = System.unique_integer([:positive])
    a = {89_000 + rem(nonce, 3_333) * 3, 2190}
    b = {elem(a, 0) + 1, 2190}
    base = Path.join(System.tmp_dir!(), "valimc-shelf-#{nonce}")

    TestScope.isolate([a, b],
      world_path: base,
      region_ticks: :manual,
      region_commit_ms: 600_000,
      regionizer: false
    )

    on_exit(fn ->
      for key <- [a, b], {pid, _} <- Valimc.TestWorld.registered(key), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    {:ok, oa} = Valimc.TestWorld.item_owner(a)
    {rx, rz} = a
    %{a: a, b: b, oa: oa, base: base, x: rx * 128, z: rz * 128}
  end

  defp bookshelf(facing \\ "south"),
    do: Registry.state("chiseled_bookshelf", %{"facing" => facing})

  defp shelf(facing \\ "south", powered \\ false),
    do: Registry.state("oak_shelf", %{"facing" => facing, "powered" => "#{powered}"})

  defp set(owner, edits) do
    {:ok, observed} = Region.observe_blocks(owner, Map.keys(edits))
    {:ok, _} = Region.set_blocks(owner, observed.fence, edits)
  end

  defp entry(owner, at), do: Valimc.TestRegion.section(owner).containers.entries[at]

  # A click on the south face at `cursor` (x across, y up), from the south.
  defp use(owner, at, held, cursor, extra \\ %{}) do
    {x, y, z} = at

    Region.menu(
      owner,
      self(),
      at,
      Map.merge(
        %{
          kind: :open,
          mode: :survival,
          eye: {x + 0.5, y + 1.6, z + 2.5},
          expires: Valimc.TestRegion.grant_expires(),
          hand: :main,
          secondary: false,
          main: held != nil,
          off: false,
          item: held && held.item_id,
          held: held,
          face: 3,
          cursor: cursor,
          hotbar: Tuple.duplicate(nil, 9),
          infinite: false
        },
        extra
      )
    )
  end

  test "a book goes in the slot the click hits and comes back out", ctx do
    at = {ctx.x + 20, 64, ctx.z + 20}
    comparator = {elem(at, 0), 64, elem(at, 2) - 1}
    TestScope.simulate(ctx.oa, ctx.a)

    set(ctx.oa, %{
      at => bookshelf(),
      comparator =>
        Registry.state("comparator", %{
          "facing" => "south",
          "mode" => "compare",
          "powered" => "false"
        })
    })

    Valimc.TestWorld.subscribe(MapSet.new([ctx.a]), MapSet.new())
    book = ItemStack.new("enchanted_book", 1)

    # The top right (slot 2) from the south: x near 1, y near 1.
    assert {:consumed, ^book} = use(ctx.oa, at, book, {0.9, 0.8, 1.0})
    assert %{slots: slots, last: 2} = entry(ctx.oa, at)
    assert elem(slots, 2) == book
    assert ChiseledBookshelf.occupied?(Valimc.TestBlocks.get(at), 2)
    assert_receive {:event, {:sound, _, 16.0, _}}

    {:ok, _} = Region.step(ctx.oa, 4)
    assert Valimc.TestRegion.section(ctx.oa).comparators[comparator] == 3

    # An occupied slot with a book in hand, or a stone: the book comes out.
    assert {:given, ^book} = use(ctx.oa, at, ItemStack.new("stone", 3), {0.9, 0.8, 1.0})
    assert elem(entry(ctx.oa, at).slots, 2) == nil
    refute ChiseledBookshelf.occupied?(Valimc.TestBlocks.get(at), 2)

    # An empty slot without a book consumes the click; a book passes off the front.
    assert :used = use(ctx.oa, at, nil, {0.1, 0.2, 1.0})
    assert :pass = use(ctx.oa, at, book, {0.1, 1.0, 0.5}, %{face: 1})
  end

  test "hoppers fill a bookshelf with books only and its state follows", ctx do
    TestScope.simulate(ctx.oa, ctx.a)
    at = {ctx.x + 30, 64, ctx.z + 20}
    {x, y, z} = at
    above = {x, y + 1, z}
    set(ctx.oa, %{at => bookshelf(), above => Registry.state("hopper", %{"facing" => "down"})})

    Valimc.TestRegion.replace_section(ctx.oa, fn section ->
      %{revision: revision} = section.containers.entries[above]
      slots = {ItemStack.new("stone", 4), ItemStack.new("book", 2), nil, nil, nil}
      {:ok, containers, _} = Containers.replace(section.containers, above, revision, slots)
      %{section | containers: containers}
    end)

    {:ok, _} = Region.step(ctx.oa, 20)
    %{slots: slots, last: last} = entry(ctx.oa, at)
    assert Enum.count(Tuple.to_list(slots), &(&1 != nil)) == 2
    assert Enum.all?(Tuple.to_list(slots), &(&1 == nil or &1 == ItemStack.new("book", 1)))
    assert last == 1
    block = Valimc.TestBlocks.get(at)
    assert ChiseledBookshelf.occupied?(block, 0) and ChiseledBookshelf.occupied?(block, 1)
    assert elem(entry(ctx.oa, above).slots, 0) == ItemStack.new("stone", 4)
  end

  test "a shelf swaps the held stack with the slot and shows its items", ctx do
    at = {ctx.x + 40, 64, ctx.z + 20}
    set(ctx.oa, %{at => shelf()})
    Valimc.TestWorld.subscribe(MapSet.new([ctx.a]), MapSet.new())

    stone = ItemStack.new("stone", 12)
    assert {:hand, nil} = use(ctx.oa, at, stone, {0.5, 0.5, 1.0})
    assert entry(ctx.oa, at).slots == {nil, stone, nil}
    # Its update tag goes to every viewer.
    assert_receive {:event, {:sound, _, 1.0e6, update}}
    assert IO.iodata_to_binary(elem(update, 1)) =~ "Items"

    dirt = ItemStack.new("dirt", 3)
    assert {:hand, ^stone} = use(ctx.oa, at, dirt, {0.5, 0.5, 1.0})
    assert entry(ctx.oa, at).slots == {nil, dirt, nil}

    # A creative player putting into an empty slot keeps the stack.
    assert {:hand, ^stone} = use(ctx.oa, at, stone, {0.1, 0.5, 1.0}, %{infinite: true})
    assert entry(ctx.oa, at).slots == {stone, dirt, nil}

    # The off hand and an empty hand on an empty slot pass.
    assert :pass = use(ctx.oa, at, stone, {0.9, 0.5, 1.0}, %{hand: :off})
    assert :pass = use(ctx.oa, at, nil, {0.9, 0.5, 1.0})

    {:ok, update} = Region.block_entity_update(ctx.oa, at)
    assert IO.iodata_to_binary(elem(update, 1)) =~ "align_items_to_bottom"
  end

  test "powered shelves link into a chain that swaps the hotbar", ctx do
    TestScope.simulate(ctx.oa, ctx.a)
    {x, y, z} = {ctx.x + 50, 64, ctx.z + 20}
    # Facing south, the chain's left is west (lower x).
    cells = for dx <- 0..2, do: {x + dx, y, z}
    set(ctx.oa, Map.new(cells, &{&1, shelf()}))
    set(ctx.oa, %{{x + 1, y - 1, z} => Registry.state("redstone_block")})
    {:ok, _} = Region.step(ctx.oa, 1)

    # Only the middle one is powered (a redstone block beneath it).
    parts = Enum.map(cells, &Shelf.part(Valimc.TestBlocks.get(&1)))
    assert Shelf.powered?(Valimc.TestBlocks.get({x + 1, y, z}))
    assert parts == ["unconnected", "unconnected", "unconnected"]

    set(ctx.oa, %{{x, y - 1, z} => Registry.state("redstone_block")})
    {:ok, _} = Region.step(ctx.oa, 1)

    assert Enum.map(Enum.take(cells, 2), &Shelf.part(Valimc.TestBlocks.get(&1))) == [
             "left",
             "right"
           ]

    hotbar = List.to_tuple(for n <- 1..9, do: ItemStack.new("stone", n))
    middle = {x + 1, y, z}

    assert {:hotbar, after_hotbar} =
             use(ctx.oa, middle, elem(hotbar, 0), {0.5, 0.5, 1.0}, %{hotbar: hotbar})

    # Two shelves take hotbar slots 3 to 8; slots 0 to 2 stay.
    assert Enum.take(Tuple.to_list(after_hotbar), 9) ==
             [elem(hotbar, 0), elem(hotbar, 1), elem(hotbar, 2), nil, nil, nil, nil, nil, nil]

    assert entry(ctx.oa, {x, y, z}).slots == {elem(hotbar, 3), elem(hotbar, 4), elem(hotbar, 5)}
    assert entry(ctx.oa, middle).slots == {elem(hotbar, 6), elem(hotbar, 7), elem(hotbar, 8)}

    # Losing power leaves the chain.
    set(ctx.oa, %{{x, y - 1, z} => Registry.state("stone")})
    {:ok, _} = Region.step(ctx.oa, 1)

    assert Enum.map(Enum.take(cells, 2), &Shelf.part(Valimc.TestBlocks.get(&1))) == [
             "unconnected",
             "unconnected"
           ]
  end

  test "a row of shelves over a section's border swaps whole", ctx do
    {:ok, {other, epoch}} = Valimc.TestWorld.item_owner(ctx.b)
    {pid, _} = ctx.oa
    {:ok, [_]} = Region.hand_over(other, pid)
    Valimc.TestWait.until(fn -> match?({^pid, _, _}, Valimc.TestWorld.lookup(ctx.b)) end)
    beyond = {pid, epoch}
    TestScope.simulate(ctx.oa, ctx.a)
    TestScope.simulate(beyond, ctx.b)

    {y, z} = {64, ctx.z + 20}
    [first, second, third] = for dx <- 126..128, do: {ctx.x + dx, y, z}
    power = Registry.state("redstone_block")
    below = fn {x, y, z} -> {x, y - 1, z} end
    set(ctx.oa, %{first => shelf(), second => shelf()})
    set(beyond, %{third => shelf()})
    set(ctx.oa, %{below.(first) => power, below.(second) => power})
    set(beyond, %{below.(third) => power})
    {:ok, _} = Region.step(ctx.oa, 1)

    assert for(at <- [first, second, third], do: Shelf.part(Valimc.TestBlocks.get(at))) ==
             ["left", "center", "right"]

    hotbar = List.to_tuple(for n <- 1..9, do: ItemStack.new("stone", n))

    assert {:hotbar, taken} =
             use(ctx.oa, second, elem(hotbar, 0), {0.5, 0.5, 1.0}, %{hotbar: hotbar})

    assert Enum.take(Tuple.to_list(taken), 9) == List.duplicate(nil, 9)
    {:ok, _} = Region.step(ctx.oa, 1)

    held = [entry(ctx.oa, first), entry(ctx.oa, second), entry(beyond, third)]
    assert Enum.flat_map(held, &Tuple.to_list(&1.slots)) == Tuple.to_list(hotbar)
  end

  test "a comparator reads a shelf from behind only; breaking spills its items", ctx do
    TestScope.simulate(ctx.oa, ctx.a)
    at = {ctx.x + 60, 64, ctx.z + 20}
    {x, y, z} = at
    # The shelf faces south; behind it is north.
    behind = {x, y, z - 1}
    beside = {x + 1, y, z}

    set(ctx.oa, %{
      at => shelf(),
      behind =>
        Registry.state("comparator", %{
          "facing" => "south",
          "mode" => "compare",
          "powered" => "false"
        }),
      beside =>
        Registry.state("comparator", %{
          "facing" => "west",
          "mode" => "compare",
          "powered" => "false"
        })
    })

    assert {:hand, nil} = use(ctx.oa, at, ItemStack.new("stone", 1), {0.1, 0.5, 1.0})
    assert {:hand, nil} = use(ctx.oa, at, ItemStack.new("dirt", 1), {0.9, 0.5, 1.0})
    {:ok, _} = Region.step(ctx.oa, 4)
    comparators = Valimc.TestRegion.section(ctx.oa).comparators
    assert comparators[behind] == 0b101
    assert comparators[beside] == 0

    assert :ok =
             Region.mine_block(ctx.oa, at, %{at => {shelf(), Registry.state("air")}}, [])

    stacks =
      for {_, %{kind: :item, stack: stack}} <-
            Valimc.TestRegion.section(ctx.oa).entities.store.entries,
          do: stack

    assert Enum.sort_by(stacks, & &1.item_id) ==
             Enum.sort_by([ItemStack.new("stone", 1), ItemStack.new("dirt", 1)], & &1.item_id)
  end
end
