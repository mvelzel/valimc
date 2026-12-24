defmodule Valimc.BeeRegionTest do
  @moduledoc """
  Bees in a region owner (VMC-043j1): one gets nectar from a flower of the
  next section and keeps it over a restart, grows crops across the border, and
  stings once. How it flies and thinks is the `bee` stage's.
  """
  use ExUnit.Case, async: false
  alias Valimc.Data.Blocks
  alias Valimc.Entity.{Body, Store}
  alias Valimc.TestScope
  alias Valimc.World.{Clock, Region}

  @bee <<48::128>>
  @pig <<49::128>>

  setup do
    nonce = System.unique_integer([:positive])
    key = {79_000 + rem(nonce, 111) * 9, 3131}
    {rx, rz} = key
    east = {rx + 1, rz}
    base = Path.join(System.tmp_dir!(), "valimc-bee-#{nonce}")

    TestScope.isolate([key, east],
      world_path: base,
      item_simulation: true,
      region_ticks: :manual,
      regionizer: false,
      random_tick_speed: 0
    )

    File.mkdir_p!(base)
    # The border between the two sections.
    {x0, z0} = {(rx + 1) * 128, rz * 128 + 64}

    for {side, xs} <- [{key, (x0 - 24)..(x0 - 1)}, {east, x0..(x0 + 23)}] do
      floor =
        for x <- xs, z <- (z0 - 24)..(z0 + 24), into: %{} do
          {{x, 63, z}, Blocks.default_state("grass_block")}
        end

      # A hive to the west, for the bee that has one.
      hive = %{{x0 - 17, 68, z0} => Blocks.default_state("beehive")}
      Valimc.TestDisk.write(base, side, :items, %{records: []})

      Valimc.TestDisk.write(
        base,
        side,
        :blocks,
        if(side == key, do: Map.merge(floor, hive), else: floor)
      )
    end

    {:ok, owner} = Valimc.TestWorld.item_owner(key)

    # The other section joins this one's owner.
    {pid, _} = owner
    {:ok, {other, epoch}} = Valimc.TestWorld.item_owner(east)
    {:ok, [_]} = Region.hand_over(other, pid)
    Valimc.TestWait.until(fn -> match?({^pid, _, _}, Valimc.TestWorld.lookup(east)) end)
    :ok = TestScope.simulate({pid, epoch}, east)

    on_exit(fn ->
      for k <- [key, east], {pid, _} <- Valimc.TestWorld.registered(k), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    ctx = %{
      key: key,
      owner: owner,
      at: {x0 - 2, z0},
      border: x0,
      beyond: {pid, epoch},
      next: east
    }

    step(ctx, 1)
    ctx
  end

  defp step(ctx, ticks) do
    {pid, _} = ctx.owner
    TestScope.simulate(pid, ctx.key)
    {:ok, _} = Region.step({pid, nil}, ticks)
  end

  defp put(ctx, owner, type, uuid, {dx, y, dz}, data) do
    {x, z} = ctx.at
    {:ok, body} = Body.spawned("minecraft:" <> type, :command)
    body = %{body | data: Map.merge(body.data, data)}
    at = {x + dx + 0.5, y, z + dz + 0.5}
    :ok = Region.drop_items(owner, [Store.body_record(body, uuid, at)])
    step(ctx, 1)
  end

  defp set(owner, edits) do
    for some <- Enum.chunk_every(edits, 32) do
      some = Map.new(some)
      {:ok, observed} = Region.observe_blocks(owner, Map.keys(some))
      {:ok, _} = Region.set_blocks(owner, observed.fence, some)
    end
  end

  defp body(owner, uuid) do
    store = Valimc.TestRegion.section(owner).entities.store

    case Store.find(store, uuid) do
      {:ok, {_, id, _}} -> Valimc.TestBodies.body(store.entries[id])
      _ -> nil
    end
  end

  defp until(ctx, fun, by, limit, taken \\ 0) do
    cond do
      fun.() -> taken
      taken >= limit -> flunk("not within #{limit} ticks")
      true -> until(tap(ctx, &step(&1, by)), fun, by, limit, taken + by)
    end
  end

  # The bee's body, in whichever of the two sections it is.
  defp bee(ctx), do: body(ctx.owner, @bee) || body(ctx.beyond, @bee)

  test "over a flower it gets nectar, which outlives a restart", ctx do
    {_, z} = ctx.at
    flower = {ctx.border, 64, z + 1}
    set(ctx.beyond, %{flower => Blocks.default_state("poppy")})
    put(ctx, ctx.owner, "bee", @bee, {0, 64.0, 0}, %{})
    until(ctx, fn -> bee(ctx).data.nectar end, 20, 1500)
    assert %{flower: ^flower, stung: false} = bee(ctx).data

    :ok = Region.flush(elem(ctx.owner, 0))
    TestScope.kill(elem(ctx.owner, 0))
    {:ok, owner} = Valimc.TestWorld.item_owner(ctx.key)
    {:ok, beyond} = Valimc.TestWorld.item_owner(ctx.next)
    again = %{ctx | owner: owner, beyond: beyond}
    step(again, 1)
    assert %{nectar: true, flower: ^flower} = bee(again).data
  end

  # VMC-045b2b.
  test "an open eyeblossom poisons it, and nothing else", ctx do
    {x, z} = ctx.at
    set(ctx.owner, %{{x, 64, z} => Blocks.default_state("open_eyeblossom")})
    put(ctx, ctx.owner, "bee", @bee, {0, 64.0, 0}, %{})
    put(ctx, ctx.owner, "pig", @pig, {0, 64.0, 0}, %{})
    poison = Valimc.Data.EffectTypes.id("poison")
    step(ctx, 1)
    assert %{^poison => [{ticks, 0, _, _, _}]} = bee(ctx).mob.living.effects
    assert ticks in 23..25
    assert body(ctx.owner, @pig).mob.living.effects == %{}
  end

  test "with nectar and a hive it grows what it flies over", ctx do
    {_, z} = ctx.at
    wheat = Blocks.default_state("wheat")
    farmland = Blocks.default_state("farmland")
    # Wheat in the next section only.
    cells = for dx <- 0..15, dz <- -9..9, do: {ctx.border + dx, z + dz}
    set(ctx.beyond, Map.new(cells, fn {cx, cz} -> {{cx, 63, cz}, farmland} end))
    set(ctx.beyond, Map.new(cells, fn {cx, cz} -> {{cx, 64, cz}, wheat} end))
    # It may not go in yet.
    data = %{nectar: true, hive: {ctx.border - 17, 68, z}, stay_out: 5000}
    put(ctx, ctx.owner, "bee", @bee, {0, 65.0, 0}, data)
    until(ctx, fn -> bee(ctx).data.crops > 0 end, 10, 1500)

    grown =
      Enum.count(cells, fn {cx, cz} ->
        {:ok, %{blocks: blocks}} = Region.observe_blocks(ctx.beyond, [{cx, 64, cz}])
        state = blocks[{cx, 64, cz}]
        Blocks.name(Blocks.block_id(state)) == "wheat" and state != wheat
      end)

    assert grown > 0
  end

  test "its sting poisons a mob once, and it knows", ctx do
    # A bee's sting poisons from normal difficulty on.
    {%{level: level}, _} = Clock.difficulty()
    :ok = Clock.configure({:difficulty, 2, true})
    on_exit(fn -> Clock.configure({:difficulty, level, true}) end)

    {:ok, pig} = Body.spawned("minecraft:pig", :command)
    pig = %{pig | mob: %{pig.mob | no_ai: true}}
    {x, z} = ctx.at
    at = {x - 5.5, 64.0, z + 0.5}
    :ok = Region.drop_items(ctx.owner, [Store.body_record(pig, @pig, at)])
    # The pig hurt it, so it turns on it.
    put(ctx, ctx.owner, "bee", @bee, {-2, 64.0, 0}, %{})
    step(ctx, 5)

    hit = %{
      source: Valimc.Living.DamageSource.new(:mob_attack),
      amount: 1.0,
      attacker: %{uuid: @pig, entity_id: 1, player: false, type: "minecraft:pig", mainhand: nil},
      position: at
    }

    {:ok, %{hurt: true}} = Region.hurt_entity(ctx.owner, @bee, hit)
    until(ctx, fn -> bee(ctx).data.stung end, 1, 200)
    assert %{anger_end: -1, angry_at: nil, rolling: false} = bee(ctx).data

    poison = Valimc.Data.EffectTypes.id("poison")
    pig = body(ctx.owner, @pig)
    assert %{^poison => [{ticks, 0, _, _, _}]} = pig.mob.living.effects
    assert ticks in 190..200
    assert pig.mob.living.health.value == 8.0
    step(ctx, 30)
    assert %{stung: true, anger_end: -1} = bee(ctx).data
  end
end
