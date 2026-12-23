defmodule Valimc.SnifferRegionTest do
  @moduledoc """
  Sniffers in a region owner (VMC-043l1): an egg cracks and hatches, faster on
  moss, and a sniffer digs up a seed and remembers where. How it thinks is
  the `sniffer` stage's.
  """
  use ExUnit.Case, async: true
  alias Valimc.Data.Blocks
  alias Valimc.Entity.{Body, Store}
  alias Valimc.Protocol.ItemStack
  alias Valimc.TestScope
  alias Valimc.World.Region

  @sniffer <<47::128>>

  setup do
    nonce = System.unique_integer([:positive])
    key = {78_000 + rem(nonce, 111) * 9, 3111}
    base = Path.join(System.tmp_dir!(), "valimc-sniffer-#{nonce}")

    TestScope.isolate([key],
      world_path: base,
      item_simulation: true,
      region_ticks: :manual,
      random_tick_speed: 0
    )

    File.mkdir_p!(base)
    Valimc.TestDisk.write(base, key, :items, %{records: []})
    {rx, rz} = key
    {x0, z0} = {rx * 128 + 64, rz * 128 + 64}

    floor =
      for x <- (x0 - 20)..(x0 + 20),
          z <- (z0 - 20)..(z0 + 20),
          into: %{},
          do: {{x, 63, z}, Blocks.default_state("grass_block")}

    Valimc.TestDisk.write(base, key, :blocks, floor)
    {:ok, owner} = Valimc.TestWorld.item_owner(key)

    on_exit(fn ->
      for {pid, _} <- Valimc.TestWorld.registered(key), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    ctx = %{key: key, owner: owner, at: {x0, z0}}
    step(ctx, 1)
    ctx
  end

  defp step(ctx, ticks) do
    {pid, _} = ctx.owner
    TestScope.simulate(pid, ctx.key)
    {:ok, _} = Region.step({pid, nil}, ticks)
  end

  defp set(ctx, edits) do
    {:ok, observed} = Region.observe_blocks(ctx.owner, Map.keys(edits))
    {:ok, _} = Region.set_blocks(ctx.owner, observed.fence, edits)
  end

  defp get(ctx, position) do
    {:ok, %{blocks: %{^position => state}}} = Region.observe_blocks(ctx.owner, [position])
    state
  end

  defp egg(hatch), do: Blocks.state("sniffer_egg", %{"hatch" => "#{hatch}"})
  defp entries(ctx), do: Map.values(Valimc.TestRegion.section(ctx.owner).entities.store.entries)

  # Steps until `fun` holds; the ticks it took.
  defp until(ctx, fun, by, limit, taken \\ 0) do
    cond do
      fun.() ->
        taken

      taken >= limit ->
        flunk("not within #{limit} ticks")

      true ->
        step(ctx, by)
        until(ctx, fun, by, limit, taken + by)
    end
  end

  test "an egg cracks twice and hatches a snifflet, twice as fast on moss", ctx do
    {x, z} = ctx.at
    {plain, moss} = {{x, 64, z}, {x + 4, 64, z}}
    set(ctx, %{{x + 4, 63, z} => Blocks.default_state("moss_block")})
    set(ctx, %{plain => egg(0), moss => egg(0)})

    for hatch <- 1..2 do
      taken = until(ctx, fn -> get(ctx, moss) == egg(hatch) end, 50, 4400)
      assert taken >= 3950
    end

    # Two cracks on moss are one elsewhere.
    assert get(ctx, plain) in [egg(0), egg(1)]
    until(ctx, fn -> get(ctx, moss) == Blocks.default_state("air") end, 50, 4400)
    assert get(ctx, plain) == egg(1)

    assert [%{entity: entity} = entry] = Enum.filter(entries(ctx), &(&1.kind == :mob))
    body = Valimc.TestBodies.body(entry)
    assert body.type == "minecraft:sniffer"
    assert body.data.age in -48_000..-47_900
    assert abs(entity.x - (x + 4.5)) < 4 and abs(entity.z - (z + 0.5)) < 4
  end

  test "it digs up a seed, and knows where it dug after a restart", ctx do
    {x, z} = ctx.at
    {:ok, body} = Body.spawned("minecraft:sniffer", :command)

    :ok =
      Region.drop_items(ctx.owner, [Store.body_record(body, @sniffer, {x + 0.5, 64.0, z + 0.5})])

    [torchflower, pitcher] =
      for name <- ~w(torchflower_seeds pitcher_pod), do: ItemStack.new(name).item_id

    seed? = &match?(%{stack: %{item_id: id}} when id in [torchflower, pitcher], &1)

    until(
      ctx,
      fn -> Enum.any?(entries(ctx), seed?) end,
      20,
      6000
    )

    dug = fn ctx ->
      entry = Enum.find(entries(ctx), &(&1.kind == :mob))
      Valimc.TestBodies.memory(entry, :sniffer_explored_positions)
    end

    until(ctx, fn -> dug.(ctx) != nil end, 10, 200)
    assert [{_, {_, 63, _}} = place] = dug.(ctx)

    :ok = Region.flush(elem(ctx.owner, 0))
    TestScope.kill(elem(ctx.owner, 0))
    {:ok, owner} = Valimc.TestWorld.item_owner(ctx.key)
    ctx = %{ctx | owner: owner}
    step(ctx, 2)
    assert [^place] = dug.(ctx)
    entry = Enum.find(entries(ctx), &(&1.kind == :mob))
    assert Valimc.TestBodies.body(entry).data.state in [0, 2]
    assert Valimc.TestBodies.memory(entry, :sniff_cooldown) != nil
  end
end
