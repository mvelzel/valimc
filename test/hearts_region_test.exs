defmodule Valimc.HeartsRegionTest do
  @moduledoc """
  Creaking hearts and their creakings in a region owner (VMC-043m4): what a
  heart holds outlives a restart, and what no heart holds goes. How a creaking
  behaves is the `creaking` stage's, how a heart's block changes `redstone`'s
  and `wild`'s, and a heart by night with a player near is in
  `Valimc.HeartsConnectionTest`.
  """
  use ExUnit.Case, async: true
  alias Valimc.Blocks.BlockEntityTypes, as: Types
  alias Valimc.Data.Blocks
  alias Valimc.Entity.{Body, Store}
  alias Valimc.TestScope
  alias Valimc.World.{BlockEntities, Region}

  @creaking <<47::128>>
  @other <<48::128>>

  setup do
    nonce = System.unique_integer([:positive])
    key = {78_000 + rem(nonce, 111) * 9, 3127}
    base = Path.join(System.tmp_dir!(), "valimc-hearts-#{nonce}")

    TestScope.isolate([key],
      world_path: base,
      item_simulation: true,
      region_ticks: :manual,
      random_tick_speed: 0
    )

    File.mkdir_p!(base)
    Valimc.TestDisk.write(base, key, :items, %{records: []})
    {rx, rz} = key
    {x0, z0} = {rx * 128 + 44, rz * 128 + 64}
    log = Blocks.state("pale_oak_log", %{"axis" => "y"})

    heart =
      Blocks.state("creaking_heart", %{
        "axis" => "y",
        "creaking_heart_state" => "dormant",
        "natural" => "true"
      })

    floor =
      for x <- (x0 - 8)..(x0 + 44),
          z <- (z0 - 8)..(z0 + 8),
          into: %{},
          do: {{x, 63, z}, Blocks.default_state("stone")}

    at = {x0, 65, z0}
    tree = %{{x0, 64, z0} => log, at => heart, {x0, 66, z0} => log}
    Valimc.TestDisk.write(base, key, :blocks, Map.merge(floor, tree))
    {:ok, owner} = Valimc.TestWorld.item_owner(key)

    on_exit(fn ->
      for {pid, _} <- Valimc.TestWorld.registered(key), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    ctx = %{key: key, owner: owner, at: at}
    step(ctx, 1)
    ctx
  end

  defp step(ctx, ticks) do
    {pid, _} = ctx.owner
    TestScope.simulate(pid, ctx.key)
    {:ok, _} = Region.step({pid, nil}, ticks)
  end

  # A creaking `dx` blocks from the heart, bound to it; `persistent` stays by day.
  defp creaking(ctx, uuid, dx, persistent) do
    {x, _, z} = ctx.at
    {:ok, body} = Body.spawned("minecraft:creaking", :spawner)
    body = %{body | mob: %{body.mob | persistent: persistent, no_ai: true}}
    body = put_in(body.data.home, ctx.at)

    :ok =
      Region.drop_items(ctx.owner, [Store.body_record(body, uuid, {x + dx + 0.5, 64.0, z + 0.5})])
  end

  # The heart holds `uuid`, as saved.
  defp hold(ctx, uuid) do
    tag = {:compound, %{"creaking" => {:int_array, uuid}}}
    {:ok, nbt} = BlockEntities.encode_nbt(tag)
    type = Types.type_named("minecraft:creaking_heart")
    {:ok, :applied} = Region.put_block_entities(ctx.owner, %{ctx.at => {type, nbt}})
  end

  defp entry(ctx, uuid \\ @creaking) do
    store = Valimc.TestRegion.section(ctx.owner).entities.store

    case Store.find(store, uuid) do
      {:ok, {_, id, _}} -> store.entries[id]
      _ -> nil
    end
  end

  defp heart(ctx), do: Valimc.TestRegion.section(ctx.owner).hearts.blocks[ctx.at]

  defp bound(ctx, opts \\ []) do
    creaking(ctx, @creaking, opts[:dx] || 4, Keyword.get(opts, :persistent, true))
    hold(ctx, @creaking)
    step(ctx, 1)
    assert entry(ctx).body.alive
  end

  test "a heart keeps its creaking through a restart, and says how near it is", ctx do
    bound(ctx)
    step(ctx, 60)
    assert %{creaking: @creaking, output: 14} = heart(ctx)
    :ok = Region.flush(elem(ctx.owner, 0))
    TestScope.kill(elem(ctx.owner, 0))
    {:ok, owner} = Valimc.TestWorld.item_owner(ctx.key)
    ctx = %{ctx | owner: owner}
    step(ctx, 60)
    assert %{creaking: @creaking, output: 14} = heart(ctx)
    at = ctx.at
    assert %{body: %{alive: true, data: %{home: ^at}}} = entry(ctx)
  end

  test "by day it lets go of one nothing made stay", ctx do
    bound(ctx, persistent: false)
    step(ctx, 30)
    assert entry(ctx) == nil
    assert heart(ctx).creaking == nil
  end

  test "one that strays too far is taken away", ctx do
    bound(ctx, dx: 33)
    step(ctx, 30)
    assert %{creaking: @creaking, output: 0} = heart(ctx)
    creaking(ctx, @other, 35, true)
    hold(ctx, @other)
    step(ctx, 30)
    assert entry(ctx, @other) == nil
    assert heart(ctx).creaking == nil
  end

  test "a heart that goes takes its creaking along at once", ctx do
    bound(ctx)
    {:ok, observed} = Region.observe_blocks(ctx.owner, [ctx.at])
    {:ok, _} = Region.set_blocks(ctx.owner, observed.fence, %{ctx.at => 0})
    step(ctx, 2)
    assert entry(ctx) == nil
  end

  test "whoever breaks the heart sees its creaking come down", ctx do
    bound(ctx)
    :ok = Region.heart_struck(ctx.owner, ctx.at, nil)
    {:ok, observed} = Region.observe_blocks(ctx.owner, [ctx.at])
    {:ok, _} = Region.set_blocks(ctx.owner, observed.fence, %{ctx.at => 0})
    step(ctx, 3)
    assert %{body: %{alive: false, data: %{tearing_down: true}}} = entry(ctx)
    step(ctx, 40)
    assert entry(ctx) != nil
    step(ctx, 10)
    assert entry(ctx) == nil
  end

  test "one its heart does not know dies", ctx do
    creaking(ctx, @other, 4, true)
    step(ctx, 3)
    assert %{body: %{alive: false, data: %{tearing_down: false}}} = entry(ctx, @other)
    step(ctx, 25)
    assert entry(ctx, @other) == nil
  end
end
