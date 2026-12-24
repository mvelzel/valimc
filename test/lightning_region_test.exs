defmodule Valimc.LightningRegionTest do
  @moduledoc """
  Lightning in a region owner (VMC-039d): what a bolt does to the entities
  around it and to the rod it strikes, a thunder roll's strike reaching the
  section that holds its column, and growing snow lifting what stands on it.
  Where bolts fall and what they do to blocks is `check_strikes.exs`' and
  `check_fluids.exs`'.
  """
  use ExUnit.Case, async: false
  alias Valimc.Data.Blocks
  alias Valimc.Entity.{Body, Store}
  alias Valimc.Protocol.ItemStack
  alias Valimc.TestScope
  alias Valimc.World.{Clock, Lightning, Region}

  setup do
    nonce = System.unique_integer([:positive])
    key = {73_000 + rem(nonce, 111) * 9, 2903}
    base = Path.join(System.tmp_dir!(), "valimc-lightning-#{nonce}")
    difficulty = elem(Clock.difficulty(), 0).level
    TestScope.isolate([key], world_path: base, item_simulation: true, region_ticks: :manual)
    File.mkdir_p!(base)
    Valimc.TestDisk.write(base, key, :items, %{records: []})
    {rx, rz} = key
    {x0, z0} = {rx * 128 + 64, rz * 128 + 64}
    stone = Blocks.default_state("stone")
    rod = Blocks.default_state("lightning_rod")

    floor =
      for x <- (x0 - 8)..(x0 + 8), z <- (z0 - 8)..(z0 + 8), into: %{}, do: {{x, 63, z}, stone}

    Valimc.TestDisk.write(base, key, :blocks, Map.put(floor, {x0, 64, z0}, rod))
    {:ok, owner} = Valimc.TestWorld.item_owner(key)

    on_exit(fn ->
      :ok = Clock.configure({:difficulty, difficulty, true})
      for {pid, _} <- Valimc.TestWorld.registered(key), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    %{key: key, owner: owner, at: {x0, z0}}
  end

  defp step(ctx, ticks) do
    {pid, _} = ctx.owner
    TestScope.simulate(pid, ctx.key)
    {:ok, _} = Region.step({pid, nil}, ticks)
  end

  defp entries(ctx), do: Map.values(Valimc.TestRegion.section(ctx.owner).entities.store.entries)

  defp bodies(ctx) do
    for entry <- entries(ctx),
        body = Valimc.TestBodies.body(entry),
        match?(%Body{}, body),
        do: {entry.entity.uuid, body}
  end

  defp mob(type, uuid, {x, z}) do
    {:ok, body} = Body.new("minecraft:" <> type)
    body = %{body | mob: %{body.mob | no_ai: true}}
    Store.body_record(body, <<uuid::128>>, {x, 64.0, z})
  end

  defp strike(ctx) do
    {x0, z0} = ctx.at
    :ok = Region.drop_items(ctx.owner, [Lightning.record({x0 + 0.5, 65.0, z0 + 0.5})])
    # Three flashes, each up to ten ticks after the last.
    step(ctx, 60)
  end

  defp types(ctx), do: ctx |> bodies() |> Enum.map(fn {_, body} -> body.type end) |> Enum.sort()

  test "a bolt charges, converts, hurts and destroys what is around it, and is gone", ctx do
    :ok = Clock.configure({:difficulty, 2, true})
    {x0, z0} = ctx.at
    near = {x0 + 1.5, z0 + 0.5}

    :ok =
      Region.drop_items(ctx.owner, [
        mob("creeper", 1, near),
        mob("pig", 2, near),
        mob("villager", 3, near),
        mob("mooshroom", 4, near),
        mob("turtle", 5, near),
        mob("cow", 6, {x0 + 6.5, z0 + 0.5}),
        # Up to three flashes hit it: more than its own health may take.
        mob("copper_golem", 8, near)
        |> put_in([:data, :weather], 3)
        |> put_in([:mob, :living, Access.key(:health), Access.key(:value)], 40.0)
        |> put_in([:mob, :attributes], %{"minecraft:max_health" => %{base: 40.0, modifiers: []}}),
        %{uuid: <<7::128>>, x: x0 + 1.5, y: 64.0, z: z0 + 1.5, stack: ItemStack.new("diamond")}
      ])

    strike(ctx)
    bodies = Map.new(bodies(ctx))
    assert bodies[<<1::128>>].data.powered
    assert bodies[<<1::128>>].mob.living.health.value < 20.0
    assert bodies[<<4::128>>].data.type == :brown or bodies[<<4::128>>].data.type == "brown"
    assert bodies[<<6::128>>].mob.living.health.value == 10.0
    # One bolt takes one stage off a copper golem (VMC-043m2).
    assert bodies[<<8::128>>].data.weather == 2

    piglin = Enum.find_value(bodies, fn {_, b} -> b.type == "minecraft:zombified_piglin" && b end)
    assert %ItemStack{} = piglin.mob.equipment.mainhand
    assert piglin.mob.persistent
    witch = Enum.find_value(bodies, fn {_, b} -> b.type == "minecraft:witch" && b end)
    assert witch.mob.persistent
    refute Map.has_key?(bodies, <<2::128>>)
    refute Map.has_key?(bodies, <<3::128>>)
    refute "minecraft:lightning_bolt" in types(ctx)
    # The turtle died, and the diamond is gone.
    refute match?(%{mob: %{living: %{health: %{value: h}}}} when h > 0, bodies[<<5::128>>])
    refute Enum.any?(entries(ctx), &match?(%{kind: :item, entity: %{uuid: <<7::128>>}}, &1))
  end

  test "in peaceful a pig stays a pig and is hurt", ctx do
    :ok = Clock.configure({:difficulty, 0, true})
    {x0, z0} = ctx.at
    :ok = Region.drop_items(ctx.owner, [mob("pig", 2, {x0 + 1.5, z0 + 0.5})])
    :ok = Region.drop_items(ctx.owner, [Lightning.record({x0 + 0.5, 65.0, z0 + 0.5})])
    step(ctx, 1)

    assert [{_, %{type: "minecraft:pig"} = pig}] =
             Enum.filter(bodies(ctx), fn {_, b} -> b.mob != nil end)

    assert pig.mob.living.health.value == 5.0
  end

  test "a thunder roll near a player strikes the rod in reach, which gives power", ctx do
    {x0, z0} = ctx.at
    player = {x0 + 30.0, 64.0, z0 + 0.0}
    random = Valimc.Data.JavaRandom.new(1)
    # Too far from any player nothing falls.
    :ok =
      Lightning.strike([{{x0 + 5, z0 + 5}, random}], :overworld, [{x0 + 900.0, 64.0, 0.0}], [])

    :ok = Lightning.strike([{{x0 + 5, z0 + 5}, random}], :overworld, [player], [])

    Valimc.TestWait.until(fn -> "minecraft:lightning_bolt" in types(ctx) end)
    assert types(ctx) == ["minecraft:lightning_bolt"]
    step(ctx, 1)
    powered = Map.new(Blocks.properties(Valimc.TestBlocks.get({x0, 64, z0})))["powered"]
    assert powered == "true"
    step(ctx, 10)
    assert Map.new(Blocks.properties(Valimc.TestBlocks.get({x0, 64, z0})))["powered"] == "false"
  end

  test "snow growing a layer lifts what stands in it", ctx do
    {x0, z0} = ctx.at
    :ok = Region.drop_items(ctx.owner, [mob("cow", 6, {x0 + 3.5, z0 + 0.5})])

    :ok =
      Valimc.TestRegion.replace_section(ctx.owner, fn state ->
        raised = [{{x0 + 3, 64, z0}, 3}]
        Valimc.World.Section.Storms.weathered(state, %{strikes: [], raised: raised})
      end)

    assert [%{entity: %{y: 64.25}}] = entries(ctx)
  end
end
