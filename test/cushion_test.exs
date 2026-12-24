defmodule Valimc.CushionTest do
  @moduledoc """
  Cushions in an owner (VMC-034r): one to a place, gone with their floor, in
  fire, under lightning and a blast. Their rules are checked against vanilla
  by `scripts/check_cushions.exs`, their saves by `Valimc.M5PersistenceTest`.
  """
  use ExUnit.Case, async: true
  alias Valimc.Data.Blocks
  alias Valimc.Entity.{Body, Cushion, Store}
  alias Valimc.Protocol.ItemStack
  alias Valimc.TestScope
  alias Valimc.World.Region

  setup do
    nonce = System.unique_integer([:positive])
    key = {118_000 + rem(nonce, 333) * 3, 3500}
    base = Path.join(System.tmp_dir!(), "valimc-cushion-#{nonce}")
    TestScope.isolate([key], world_path: base, item_simulation: true, region_ticks: :manual)

    on_exit(fn ->
      for {pid, _} <- Valimc.TestWorld.registered(key), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    {:ok, owner} = Valimc.TestWorld.owner(key)
    {rx, rz} = key
    {x, z} = {rx * 128 + 40, rz * 128 + 40}
    floor = for dx <- 0..8, dz <- 0..2, do: {x + dx, 69, z + dz}
    set(owner, Map.new(floor, &{&1, Blocks.default_state("stone")}))
    :ok = TestScope.simulate(owner, key)
    %{owner: owner, x: x, z: z}
  end

  defp set(owner, edits) do
    {:ok, observed} = Region.observe_blocks(owner, Map.keys(edits))
    {:ok, _} = Region.set_blocks(owner, observed.fence, edits)
  end

  defp lay(ctx, dx, y \\ 70.0, colour \\ "red") do
    Region.lay_cushion(ctx.owner, %{
      cell: {ctx.x + dx, floor(y), ctx.z + 1},
      position: {ctx.x + dx + 0.5, y, ctx.z + 1.5},
      yaw: 90.0,
      stack: ItemStack.new(colour <> "_cushion"),
      operator: false
    })
  end

  defp entries(ctx),
    do: Map.values(Valimc.TestRegion.section(ctx.owner).entities.store.entries)

  # Where cushions lie, in blocks from the first.
  defp laid(ctx) do
    Enum.sort(
      for %{body: %Body{type: "minecraft:cushion"}, entity: e} <- entries(ctx),
          do: trunc(e.x - ctx.x)
    )
  end

  defp dropped(ctx),
    do: Enum.sort(for %{stack: stack} <- entries(ctx), do: {stack.item_id, stack.count})

  defp item(colour), do: {ItemStack.new(colour <> "_cushion").item_id, 1}

  test "one lies in a place, and goes within 101 ticks of its floor", ctx do
    assert :ok = lay(ctx, 0)
    assert {:error, :no_place} = lay(ctx, 0, 70.0, "blue")
    assert {:error, :no_place} = lay(ctx, 0, 70.05, "blue")
    assert {:error, :no_place} = lay(ctx, 1, 71.0)
    assert :ok = lay(ctx, 1, 70.0, "blue")
    {:ok, _} = Region.step(ctx.owner, 102)
    assert laid(ctx) == [0, 1]

    set(ctx.owner, %{{ctx.x, 69, ctx.z + 1} => 0})
    {:ok, _} = Region.step(ctx.owner, 101)
    assert laid(ctx) == [1] and dropped(ctx) == [item("red")]
  end

  test "fire, lightning and a blast take them; lightning spares what it drops", ctx do
    for dx <- [0, 4, 8], do: assert(:ok = lay(ctx, dx))
    set(ctx.owner, %{{ctx.x, 70, ctx.z + 1} => Blocks.default_state("fire")})
    {:ok, _} = Region.step(ctx.owner, 101)
    refute 0 in laid(ctx)

    [struck] = for %{body: %Body{}, entity: e} <- entries(ctx), e.x == ctx.x + 4.5, do: e
    before = length(dropped(ctx))

    Valimc.TestRegion.replace_section(ctx.owner, fn section ->
      id = struck.entity_id
      store = section.entities.store
      hit = {section.key, store, store.entries[id]}
      Valimc.World.Section.Hangings.thunder(section, id, hit)
    end)

    assert laid(ctx) == [8] and length(dropped(ctx)) == before + 1
    [spared] = for %{stack: _, entity: e, motion: m} <- entries(ctx), e.x > ctx.x + 4, do: m
    assert spared.spared > 0

    tnt = Store.body_record(Body.primed_tnt(1), <<8::128>>, {ctx.x + 8.0, 70.5, ctx.z + 1.5})
    :ok = Region.drop_items(ctx.owner, [tnt])
    {:ok, _} = Region.step(ctx.owner, 3)
    assert laid(ctx) == []
  end

  test "the sixteen colours are items that lay their own", ctx do
    assert length(Cushion.colours()) == 16
    assert :ok = lay(ctx, 2, 70.0, "light_gray")
    [%{body: body, entity: e}] = entries(ctx)
    assert body.data.colour == "light_gray" and body.yaw == 90.0
    {:ok, picked} = Region.picked_entity(ctx.owner, e.uuid)
    assert {picked.item_id, picked.count} == item("light_gray")
  end
end
