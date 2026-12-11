defmodule Valimc.LecternRegionTest do
  @moduledoc """
  Lecterns in region owners (VMC-032c6c): a book goes on, the menu opens on
  it, its buttons turn pages with a pulse a comparator and the block show,
  and take the book; hoppers leave it alone, breaking drops it, and the book
  and page come back after a restart.
  """
  use ExUnit.Case, async: true
  alias Valimc.Blocks.Lectern
  alias Valimc.Data.Blocks, as: Registry
  alias Valimc.Protocol.ItemStack
  alias Valimc.TestScope
  alias Valimc.World.Region

  setup do
    nonce = System.unique_integer([:positive])
    a = {92_000 + rem(nonce, 3_333) * 3, 2290}
    base = Path.join(System.tmp_dir!(), "valimc-lectern-#{nonce}")

    TestScope.isolate([a],
      world_path: base,
      region_ticks: :manual,
      region_commit_ms: 600_000,
      regionizer: false
    )

    on_exit(fn ->
      for {pid, _} <- Valimc.TestWorld.registered(a), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    {:ok, oa} = Valimc.TestWorld.item_owner(a)
    {rx, rz} = a
    %{a: a, oa: oa, base: base, x: rx * 128, z: rz * 128}
  end

  defp lectern(facing \\ "south"), do: Registry.state("lectern", %{"facing" => facing})

  defp set(owner, edits) do
    {:ok, observed} = Region.observe_blocks(owner, Map.keys(edits))
    {:ok, _} = Region.set_blocks(owner, observed.fence, edits)
  end

  defp entry(owner, at), do: Valimc.TestRegion.section(owner).containers.entries[at]

  # A book of `pages` pages.
  defp book(pages) do
    content = %{"pages" => for(n <- 1..pages//1, do: %{"raw" => "page #{n}", "filtered" => nil})}

    %{
      ItemStack.new("writable_book", 1)
      | components: %{"minecraft:writable_book_content" => content}
    }
  end

  defp grant(at, kind, held, extra) do
    {x, y, z} = at

    Map.merge(
      %{
        kind: kind,
        mode: :survival,
        eye: {x + 0.5, y + 1.6, z + 2.5},
        expires: Valimc.TestRegion.grant_expires(),
        hand: :main,
        secondary: false,
        main: held != nil,
        off: false,
        item: held && held.item_id,
        held: held,
        face: 1,
        cursor: {0.5, 1.0, 0.5}
      },
      extra
    )
  end

  defp use(owner, at, held, extra \\ %{}),
    do: Region.menu(owner, self(), at, grant(at, :open, held, extra))

  defp button(owner, at, button, extra \\ %{}) do
    revision = entry(owner, at).revision

    Region.menu(
      owner,
      self(),
      at,
      grant(
        at,
        :click,
        nil,
        Map.merge(%{menu: :lectern, revision: revision, button: button}, extra)
      )
    )
  end

  test "a book goes on, opens the menu and pages pulse the lectern", ctx do
    TestScope.simulate(ctx.oa, ctx.a)
    at = {ctx.x + 20, 64, ctx.z + 20}
    {x, y, z} = at
    comparator = {x, y, z - 1}

    set(ctx.oa, %{
      at => lectern(),
      comparator =>
        Registry.state("comparator", %{
          "facing" => "south",
          "mode" => "compare",
          "powered" => "false"
        })
    })

    Valimc.TestWorld.subscribe(MapSet.new([ctx.a]), MapSet.new())

    # Nothing in hand passes; a stone is consumed; a book goes on.
    assert :pass = use(ctx.oa, at, nil)
    assert :used = use(ctx.oa, at, ItemStack.new("stone", 1))
    held = %{book(5) | count: 3}
    assert {:consumed, ^held} = use(ctx.oa, at, held)
    assert %{slots: {placed}, page: 0} = entry(ctx.oa, at)
    assert placed == book(5)
    assert Lectern.has_book?(Valimc.TestBlocks.get(at))
    assert_receive {:event, {:sound, _, 16.0, _}}

    # With a book, a use opens its menu, whatever the hand holds.
    assert {:lectern, _, %{slots: {_}, page: 0}} = use(ctx.oa, at, ItemStack.new("stone", 1))

    # The next page pulses the lectern; a comparator reads 1 + floor(1/4 * 14).
    assert :used = button(ctx.oa, at, 2)
    assert entry(ctx.oa, at).page == 1

    assert Valimc.TestBlocks.get(at) |> Registry.properties() |> List.keyfind("powered", 0) ==
             {"powered", "true"}

    {:ok, _} = Region.step(ctx.oa, 4)

    assert Valimc.TestBlocks.get(at) |> Registry.properties() |> List.keyfind("powered", 0) ==
             {"powered", "false"}

    assert Valimc.TestRegion.section(ctx.oa).comparators[comparator] == 4

    # A jump past the end stops at the last page; back again; the same page
    # does nothing.
    assert :used = button(ctx.oa, at, 109)
    assert entry(ctx.oa, at).page == 4
    assert :used = button(ctx.oa, at, 2)
    assert entry(ctx.oa, at).page == 4
    assert :used = button(ctx.oa, at, 1)
    assert entry(ctx.oa, at).page == 3

    # An adventure player may not take it; a survival player takes it.
    assert :used = button(ctx.oa, at, 3, %{mode: :adventure})
    assert %{slots: {_}} = entry(ctx.oa, at)
    assert {:given, ^placed} = button(ctx.oa, at, 3)
    assert %{slots: {nil}, page: 0} = entry(ctx.oa, at)
    refute Lectern.has_book?(Valimc.TestBlocks.get(at))

    # Without a book the menu does not open.
    assert :used = use(ctx.oa, at, ItemStack.new("stone", 1))
  end

  test "hoppers leave a lectern alone; breaking drops the book above its front", ctx do
    TestScope.simulate(ctx.oa, ctx.a)
    at = {ctx.x + 30, 64, ctx.z + 20}
    {x, y, z} = at
    below = {x, y - 1, z}

    set(ctx.oa, %{at => lectern("east"), below => Registry.state("hopper", %{"facing" => "down"})})

    assert {:consumed, _} = use(ctx.oa, at, book(2))

    {:ok, _} = Region.step(ctx.oa, 20)
    assert %{slots: {%ItemStack{}}} = entry(ctx.oa, at)
    assert entry(ctx.oa, below).slots == Tuple.duplicate(nil, 5)

    block = Valimc.TestBlocks.get(at)
    assert :ok = Region.mine_block(ctx.oa, at, %{at => {block, Registry.state("air")}}, [])

    [record] =
      for {_, %{kind: :item} = record} <-
            Valimc.TestRegion.section(ctx.oa).entities.store.entries,
          do: record

    assert record.stack == book(2)
    assert {record.entity.x, record.entity.y, record.entity.z} == {x + 0.75, y + 1.0, z + 0.5}
  end

  test "the book and page come back after a restart", ctx do
    at = {ctx.x + 40, 64, ctx.z + 20}
    set(ctx.oa, %{at => lectern()})
    assert {:consumed, _} = use(ctx.oa, at, book(4))
    assert :used = button(ctx.oa, at, 102)

    {pid, _} = ctx.oa
    :ok = Region.flush(pid)
    TestScope.kill(pid)
    {:ok, oa} = Valimc.TestWorld.item_owner(ctx.a)

    assert %{slots: {book}, page: 2} = entry(oa, at)
    assert book == book(4)
  end
end
