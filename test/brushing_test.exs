defmodule Valimc.BrushingTest do
  @moduledoc """
  Suspicious blocks in their owners (VMC-034t): what a brush uncovers stays
  through a crash, the brushes go along to another group, the last drops the
  find in the section beside, and a block left alone covers itself up again.
  How far each brush gets is checked against vanilla by `check_brushing.exs`.
  """
  use ExUnit.Case, async: true
  alias Valimc.Blocks.Brushable
  alias Valimc.Data.{Blocks, NBT}
  alias Valimc.{TestRegion, TestScope, TestWait, TestWorld}
  alias Valimc.World.{BlockEntities, Region}

  setup do
    nonce = System.unique_integer([:positive])
    a = {97_000 + rem(nonce, 333) * 3, 3700}
    b = {elem(a, 0) + 1, 3700}
    base = Path.join(System.tmp_dir!(), "valimc-brushing-#{nonce}")

    TestScope.isolate([a, b],
      world_path: base,
      item_simulation: true,
      region_ticks: :manual,
      regionizer: false
    )

    on_exit(fn ->
      for key <- [a, b], {pid, _} <- TestWorld.registered(key), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    {ax, az} = a
    # The last column of `a`: east of it is `b`'s.
    ctx = %{a: a, b: b, at: {ax * 128 + 127, 64, az * 128 + 40}}
    {x, _, z} = ctx.at
    set(ctx, %{{x, 63, z} => state("stone"), ctx.at => state("suspicious_sand")})
    loot(ctx, "desert_pyramid")
    ctx
  end

  defp state(name, properties \\ %{}), do: Blocks.state(name, properties)

  defp owner(key) do
    {:ok, owner} = TestWorld.item_owner(key)
    owner
  end

  defp set(ctx, edits) do
    {:ok, observed} = Region.observe_blocks(owner(ctx.a), Map.keys(edits))
    {:ok, _} = Region.set_blocks(owner(ctx.a), observed.fence, edits)
  end

  defp loot(ctx, table) do
    fields = %{
      "LootTable" => {:string, "minecraft:archaeology/" <> table},
      "LootTableSeed" => {:long, 7}
    }

    {:ok, nbt} = BlockEntities.encode_nbt({:compound, fields})
    entry = %{ctx.at => {Brushable.type_id(), nbt}}
    {:ok, :applied} = Region.put_block_entities(owner(ctx.a), entry)
  end

  defp step(ctx, ticks) do
    {pid, _} = owner(ctx.a)
    for key <- [ctx.a, ctx.b], elem(owner(key), 0) == pid, do: TestScope.simulate(pid, key)
    {:ok, _} = Region.step({pid, nil}, ticks)
  end

  defp brush(ctx), do: Region.brush(owner(ctx.a), ctx.at, 5, 0.0)

  defp dusted(ctx) do
    {:ok, %{blocks: blocks}} = Region.observe_blocks(owner(ctx.a), [ctx.at])
    Map.new(Blocks.properties(blocks[ctx.at]))["dusted"]
  end

  defp kept(ctx) do
    {:ok, %{nbt: nbt}} = Region.block_entity(owner(ctx.a), ctx.at)
    {:ok, {:compound, fields}} = NBT.read(nbt)
    fields
  end

  defp crash(key) do
    {pid, _} = owner(key)
    :ok = Region.flush(pid)
    TestScope.kill(pid)
  end

  test "what a brush uncovers is kept, and falls out beside it at the last", ctx do
    assert brush(ctx) == {:ok, %{done: false, table: "minecraft:archaeology/desert_pyramid"}}
    assert dusted(ctx) == "1"
    assert %{"item" => {:compound, %{"id" => {:string, find}}}} = fields = kept(ctx)
    assert Map.keys(fields) == ["item"]

    # The side is what clients hear, not what is kept.
    {:ok, {:compound, shown}} =
      NBT.read(
        TestRegion.section(owner(ctx.a)).block_entities.entries[ctx.at].update
        |> then(&<<10, 0, 0, binary_part(&1, 1, byte_size(&1) - 1)::binary>>)
      )

    assert shown["hit_direction"] == {:byte, 5} and is_map_key(shown, "item")

    # The brushes are forgotten in a crash, as in vanilla; the find is not.
    crash(ctx.a)
    assert dusted(ctx) == "1" and kept(ctx) == fields

    for _ <- 1..4 do
      step(ctx, 10)
      assert brush(ctx) == {:ok, %{done: false, table: nil}}
    end

    assert dusted(ctx) == "2"
    # Its section moves to the group beside it, and the brushes with it.
    {pid, _} = owner(ctx.a)
    {to, _} = owner(ctx.b)
    {:ok, [_]} = Region.hand_over(pid, to)
    TestWait.until(fn -> elem(owner(ctx.a), 0) == to end)

    for _ <- 1..5 do
      step(ctx, 10)
      assert {:ok, %{done: false}} = brush(ctx)
    end

    assert dusted(ctx) == "3"
    step(ctx, 10)
    assert {:ok, %{done: true}} = brush(ctx)
    assert dusted(ctx) == nil
    step(ctx, 1)

    assert [%{stack: stack}] =
             for(
               {_, %{kind: :item} = item} <-
                 TestRegion.section(owner(ctx.b)).entities.store.entries,
               do: item
             )

    assert Valimc.Protocol.ItemTypes.item(stack.item_id)["name"] == find
    assert {:error, :missing} = brush(ctx)
  end

  test "one left alone covers itself up again", ctx do
    for _ <- 1..3 do
      {:ok, _} = brush(ctx)
      step(ctx, 10)
    end

    assert dusted(ctx) == "2"
    step(ctx, 60)
    assert dusted(ctx) == "0"
    assert TestRegion.section(owner(ctx.a)).brushing == %{}
  end
end
