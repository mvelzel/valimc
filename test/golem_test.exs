defmodule Valimc.GolemTest do
  @moduledoc """
  Golems built of blocks and the snow golem (VMC-043m1): a pumpkin set by a
  hand or a dispenser completes one however it lies, a snow golem leaves snow,
  throws snowballs at monsters and loses its pumpkin to shears, as a bogged
  loses its mushrooms. Copper golems (VMC-043m2) come with their chest, give
  back what they hold, take wax and an axe, and turn to statues.
  """
  use ExUnit.Case, async: true
  alias Valimc.Data.Blocks
  alias Valimc.Entity.{Body, Store}
  alias Valimc.Protocol.ItemStack
  alias Valimc.TestScope
  alias Valimc.World.{Containers, Region}

  @y 70

  setup do
    nonce = System.unique_integer([:positive])
    key = {118_000 + rem(nonce, 333) * 3, 3600}
    base = Path.join(System.tmp_dir!(), "valimc-golem-#{nonce}")
    TestScope.isolate(key, world_path: base, item_simulation: true, region_ticks: :manual)

    on_exit(fn ->
      for {pid, _} <- Valimc.TestWorld.registered(key), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    {:ok, owner} = Valimc.TestWorld.owner(key)
    {rx, rz} = key
    ctx = %{key: key, owner: owner, x: rx * 128 + 40, z: rz * 128 + 40}
    :ok = TestScope.simulate(owner, key)

    for dx <- -5..5,
        do: set(ctx, for(dz <- -5..5, do: {{dx, -1, dz}, Blocks.default_state("stone")}))

    ctx
  end

  defp at(ctx, {dx, dy, dz}), do: {ctx.x + dx, @y + dy, ctx.z + dz}

  defp set(ctx, edits) do
    edits = Map.new(edits, fn {cell, state} -> {at(ctx, cell), state} end)
    {:ok, observed} = Region.observe_blocks(ctx.owner, Map.keys(edits))
    {:ok, _} = Region.set_blocks(ctx.owner, observed.fence, edits)
  end

  defp build(ctx, cells),
    do: for({cell, name} <- cells, do: set(ctx, [{cell, Blocks.default_state(name)}]))

  defp blocks(ctx, cells) do
    cells = Enum.map(cells, &at(ctx, &1))
    {:ok, observed} = Region.observe_blocks(ctx.owner, cells)
    for cell <- cells, do: observed.blocks[cell]
  end

  defp entries(ctx), do: Map.values(Valimc.TestRegion.section(ctx.owner).entities.store.entries)
  defp mobs(ctx, type), do: for(%{kind: :mob, body: %{type: ^type}} = e <- entries(ctx), do: e)
  defp items(ctx), do: for(%{kind: :item, stack: stack} <- entries(ctx), do: stack.item_id)
  defp item(name), do: ItemStack.new(name).item_id

  defp summon(ctx, type, uuid, {dx, dz}, data \\ %{}) do
    {:ok, body} = Body.new(type)
    body = %{body | data: Map.merge(body.data, data)}
    place = {ctx.x + dx + 0.5, @y * 1.0, ctx.z + dz + 0.5}
    :ok = Region.drop_items(ctx.owner, [Store.body_record(body, uuid, place)])
  end

  defp until(ctx, ticks, test) do
    Enum.any?(1..ticks, fn _ ->
      {:ok, _} = Region.step(ctx.owner, 1)
      test.()
    end) || flunk("nothing in #{ticks} ticks")
  end

  test "a pumpkin on two snow blocks is a snow golem, upright or lying", ctx do
    up = [{{0, 0, 0}, "snow_block"}, {{0, 1, 0}, "snow_block"}, {{0, 2, 0}, "carved_pumpkin"}]
    build(ctx, Enum.take(up, 2))
    assert mobs(ctx, "minecraft:snow_golem") == []
    build(ctx, Enum.drop(up, 2))
    assert [%{entity: golem, body: body}] = mobs(ctx, "minecraft:snow_golem")
    assert {golem.x, golem.y, golem.z} == {ctx.x + 0.5, @y + 0.05, ctx.z + 0.5}
    assert body.data.pumpkin
    air = Blocks.default_state("air")
    assert blocks(ctx, for({cell, _} <- up, do: cell)) == [air, air, air]

    build(ctx, [
      {{3, 0, 3}, "jack_o_lantern"},
      {{3, 0, 2}, "snow_block"},
      {{3, 0, 1}, "snow_block"}
    ])

    # Only the pumpkin, set last, looks for one.
    assert [_] = mobs(ctx, "minecraft:snow_golem")
    set(ctx, [{{3, 0, 3}, air}])
    build(ctx, [{{3, 0, 3}, "jack_o_lantern"}])
    assert [_, _] = mobs(ctx, "minecraft:snow_golem")
  end

  test "iron blocks and a pumpkin are an iron golem a player made", ctx do
    body = [{0, 0, 0}, {0, 1, 0}, {0, 1, -1}, {0, 1, 1}]
    build(ctx, for(cell <- body, do: {cell, "iron_block"}))
    set(ctx, [{{0, 0, 1}, Blocks.default_state("stone")}])
    build(ctx, [{{0, 2, 0}, "carved_pumpkin"}])
    assert mobs(ctx, "minecraft:iron_golem") == []
    air = Blocks.default_state("air")
    set(ctx, [{{0, 0, 1}, air}])
    set(ctx, [{{0, 2, 0}, air}])
    build(ctx, [{{0, 2, 0}, "carved_pumpkin"}])
    assert [%{entity: golem, body: made}] = mobs(ctx, "minecraft:iron_golem")
    assert {golem.x, golem.y, golem.z} == {ctx.x + 0.5, @y + 0.05, ctx.z + 0.5}
    assert made.data.player_created
    assert Enum.uniq(blocks(ctx, [{0, 2, 0} | body])) == [air]
  end

  test "iron ingots mend an iron golem by a quarter each, until it is whole", ctx do
    golem = <<1::128>>
    {:ok, body} = Body.new("minecraft:iron_golem")
    body = put_in(body.mob.living.health.value, 60.0)
    place = {ctx.x + 0.5, @y * 1.0, ctx.z + 0.5}
    :ok = Region.drop_items(ctx.owner, [Store.body_record(body, golem, place)])

    health = fn ->
      [mob] = mobs(ctx, "minecraft:iron_golem")
      Valimc.TestBodies.entry(mob).body.mob.living.health.value
    end

    assert use_on(ctx, "gold_ingot", golem) == :pass
    assert {:ok, %{hand: {:use, 1}, swing: true}} = use_on(ctx, "iron_ingot", golem)
    assert health.() == 85.0
    assert {:ok, %{hand: {:use, 1}}} = use_on(ctx, "iron_ingot", golem)
    assert health.() == 100.0
    assert use_on(ctx, "iron_ingot", golem) == :pass
  end

  test "a dispenser sets its pumpkin only where it completes a golem", ctx do
    facing = %{"facing" => "east", "triggered" => "false"}
    set(ctx, [{{-1, 2, 0}, Blocks.state("dispenser", facing)}])
    cell = at(ctx, {-1, 2, 0})

    Valimc.TestRegion.replace_section(ctx.owner, fn section ->
      {:ok, held} = Containers.observe(section.containers, cell)
      slots = put_elem(held.slots, 0, ItemStack.new("carved_pumpkin", 2))
      {:ok, next, _} = Containers.replace(section.containers, cell, held.revision, slots)
      %{section | containers: next}
    end)

    held = fn ->
      {:ok, held} =
        Containers.observe(Valimc.TestRegion.section(ctx.owner).containers, cell)

      elem(held.slots, 0).count
    end

    build(ctx, [{{0, 0, 0}, "snow_block"}, {{-1, 3, 0}, "redstone_block"}])
    {:ok, _} = Region.step(ctx.owner, 6)
    assert held.() == 2 and items(ctx) == []
    air = Blocks.default_state("air")
    set(ctx, [{{-1, 3, 0}, air}])
    {:ok, _} = Region.step(ctx.owner, 6)
    build(ctx, [{{0, 1, 0}, "snow_block"}, {{-1, 3, 0}, "redstone_block"}])
    {:ok, _} = Region.step(ctx.owner, 6)
    assert held.() == 1
    assert [_] = mobs(ctx, "minecraft:snow_golem")
  end

  test "a snow golem leaves snow and throws snowballs at a zombie", ctx do
    summon(ctx, "minecraft:snow_golem", <<1::128>>, {0, 0})
    {:ok, _} = Region.step(ctx.owner, 2)
    assert blocks(ctx, [{0, 0, 0}]) == [Blocks.default_state("snow")]
    summon(ctx, "minecraft:zombie", <<2::128>>, {4, 0})

    until(ctx, 60, fn ->
      Enum.any?(entries(ctx), &match?(%{body: %{type: "minecraft:snowball"}}, &1))
    end)
  end

  test "shears take a snow golem's pumpkin and a bogged's mushrooms", ctx do
    summon(ctx, "minecraft:snow_golem", <<1::128>>, {0, 0})
    summon(ctx, "minecraft:bogged", <<2::128>>, {4, 0})
    request = %{item: ItemStack.new("minecraft:shears"), infinite: false, player: <<9::128>>}

    for uuid <- [<<1::128>>, <<2::128>>] do
      assert {:ok, %{hand: {:wear, 1}, swing: false}} =
               Region.interact_entity(ctx.owner, uuid, request)
    end

    assert [%{body: %{data: %{pumpkin: false}}}] = mobs(ctx, "minecraft:snow_golem")
    assert [%{body: %{data: %{sheared: true}}}] = mobs(ctx, "minecraft:bogged")
    items = items(ctx)
    assert item("carved_pumpkin") in items
    assert Enum.any?(items, &(&1 in [item("red_mushroom"), item("brown_mushroom")]))

    # Sheared, neither gives anything more.
    for uuid <- [<<1::128>>, <<2::128>>],
        do:
          refute(
            match?({:ok, %{hand: {:wear, 1}}}, Region.interact_entity(ctx.owner, uuid, request))
          )

    assert Enum.sort(items(ctx)) == Enum.sort(items)
  end

  defp use_on(ctx, item, uuid) do
    request = %{
      item: item && ItemStack.new(item),
      infinite: false,
      player: <<9::128>>,
      position: {ctx.x + 3.5, @y * 1.0, ctx.z + 0.5}
    }

    Region.interact_entity(ctx.owner, uuid, request)
  end

  defp copper(ctx), do: hd(mobs(ctx, "minecraft:copper_golem")).body

  defp keep(ctx, uuid, place, change) do
    {:ok, body} = Body.new("minecraft:copper_golem")
    place = {ctx.x + place + 0.5, @y * 1.0, ctx.z + 0.5}
    :ok = Region.drop_items(ctx.owner, [Store.body_record(change.(body), uuid, place)])
  end

  test "a pumpkin on weathered copper is a copper golem with its chest", ctx do
    build(ctx, [{{0, 0, 0}, "waxed_weathered_cut_copper"}, {{0, 1, 0}, "carved_pumpkin"}])
    assert mobs(ctx, "minecraft:copper_golem") == []
    build(ctx, [{{2, 0, 0}, "waxed_weathered_copper"}, {{2, 1, 0}, "carved_pumpkin"}])
    assert copper(ctx).data.weather == 2
    [chest, head] = blocks(ctx, [{2, 0, 0}, {2, 1, 0}])
    assert Blocks.name(Blocks.block_id(chest)) == "waxed_weathered_copper_chest"
    assert head == Blocks.default_state("air")
  end

  test "a copper golem takes honeycomb, an axe and shears, and gives what it holds", ctx do
    golem = <<1::128>>

    keep(ctx, golem, 0, fn body ->
      equipment = %{mainhand: ItemStack.new("diamond", 3), saddle: ItemStack.new("poppy")}

      %{
        body
        | data: %{body.data | weather: 1},
          mob: %{body.mob | equipment: Map.merge(body.mob.equipment, equipment)}
      }
    end)

    assert {:ok, %{hand: {:use, 1}, swing: true}} = use_on(ctx, "honeycomb", golem)
    assert %{weather: 1, next_weather: -2} = copper(ctx).data
    assert use_on(ctx, "honeycomb", golem) == :pass
    assert {:ok, %{hand: {:wear, 1}}} = use_on(ctx, "iron_axe", golem)
    assert %{weather: 1, next_weather: -1} = copper(ctx).data
    assert {:ok, %{hand: {:wear, 1}}} = use_on(ctx, "iron_axe", golem)
    assert copper(ctx).data.weather == 0
    assert use_on(ctx, "iron_axe", golem) == :pass
    assert {:ok, %{hand: {:wear, 1}}} = use_on(ctx, "shears", golem)
    assert use_on(ctx, "shears", golem) == :pass
    assert {:ok, %{hand: :keep}} = use_on(ctx, nil, golem)
    assert use_on(ctx, nil, golem) == :pass
    assert Enum.sort(items(ctx)) == Enum.sort([item("poppy"), item("diamond")])
  end

  test "an iron golem's poppy stays on a copper golem until it is a statue", ctx do
    around = for x <- -1..1, z <- -1..1, y <- 0..1, {x, z} != {0, 0}, do: {x, y, z}
    build(ctx, for(cell <- around, do: {cell, "stone"}))

    keep(ctx, <<1::128>>, 0, fn body ->
      data = %{body.data | weather: 3, next_weather: 0}
      %{body | data: data, custom_name: {:string, "Rusty"}}
    end)

    for _ <- 1..2 do
      Valimc.TestRegion.replace_section(
        ctx.owner,
        &Valimc.World.Section.Mobs.flower(<<1::128>>, &1)
      )
    end

    until(ctx, 3000, fn -> mobs(ctx, "minecraft:copper_golem") == [] end)
    assert items(ctx) == [item("poppy")]
    [statue] = blocks(ctx, [{0, 0, 0}])
    assert Blocks.name(Blocks.block_id(statue)) == "oxidized_copper_golem_statue"
    section = Valimc.TestRegion.section(ctx.owner)
    tag = Valimc.World.Section.BlockData.tag(section, at(ctx, {0, 0, 0}))
    stack = Valimc.Blocks.BlockData.picked(statue, tag, false)
    assert stack.components["minecraft:custom_name"] == {:string, "Rusty"}
  end
end
