defmodule Valimc.CauldronRegionTest do
  @moduledoc """
  Bodies in cauldrons and powder snow in a region owner (VMC-005f): lava
  burns them, water and powder snow put a burning one out and lose a level.
  The contacts and the levels are the `fire_contact` and `fire_geometry`
  stages'.
  """
  use ExUnit.Case, async: false
  alias Valimc.Data.Blocks
  alias Valimc.Entity.{Body, ItemMotionState, Store}
  alias Valimc.Protocol.ItemStack
  alias Valimc.TestScope
  alias Valimc.World.{GameRules, Region}

  setup do
    nonce = System.unique_integer([:positive])
    key = {78_000 + rem(nonce, 111) * 9, 3111}
    base = Path.join(System.tmp_dir!(), "valimc-cauldron-#{nonce}")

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
      for x <- (x0 - 4)..(x0 + 4),
          z <- (z0 - 4)..(z0 + 4),
          into: %{},
          do: {{x, 63, z}, Blocks.default_state("stone")}

    Valimc.TestDisk.write(base, key, :blocks, floor)
    {:ok, owner} = Valimc.TestWorld.item_owner(key)

    on_exit(fn ->
      GameRules.set(:mob_griefing, true)
      for {pid, _} <- Valimc.TestWorld.registered(key), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    ctx = %{key: key, owner: owner, cell: {x0, 64, z0}}
    step(ctx, 1)
    ctx
  end

  defp step(ctx, ticks) do
    {pid, _} = ctx.owner
    TestScope.simulate(pid, ctx.key)
    {:ok, _} = Region.step({pid, nil}, ticks)
  end

  defp fill(ctx, state) do
    {:ok, observed} = Region.observe_blocks(ctx.owner, [ctx.cell])
    {:ok, _} = Region.set_blocks(ctx.owner, observed.fence, %{ctx.cell => state})
  end

  defp level(name, level), do: Blocks.state(name, %{"level" => Integer.to_string(level)})

  defp block(ctx) do
    {:ok, observed} = Region.observe_blocks(ctx.owner, [ctx.cell])
    observed.blocks[ctx.cell]
  end

  defp entry(ctx, uuid) do
    entries = Valimc.TestRegion.section(ctx.owner).entities.store.entries
    Enum.find(Map.values(entries), &(&1.entity.uuid == uuid))
  end

  defp living(ctx, uuid), do: Valimc.TestBodies.body(entry(ctx, uuid)).mob.living

  # Narrow enough to stand in a cauldron, and no sun sets it alight.
  defp creeper(ctx, uuid, fire) do
    {x, y, z} = ctx.cell
    {:ok, body} = Body.new("minecraft:creeper")
    body = put_in(body.mob.living.fire_ticks, fire)
    record = Store.body_record(body, uuid, {x + 0.5, y + 0.25, z + 0.5})
    :ok = Region.drop_items(ctx.owner, [record])
  end

  defp item(ctx, name, fire) do
    uuid = :crypto.strong_rand_bytes(16)
    {x, y, z} = ctx.cell
    motion = %ItemMotionState{fire_ticks: fire}
    at = %{uuid: uuid, x: x + 0.5, y: y + 0.3, z: z + 0.5}

    :ok =
      Region.drop_items(ctx.owner, [Map.merge(at, %{stack: ItemStack.new(name), motion: motion})])

    uuid
  end

  test "water puts a burning mob out for a level, one of powder snow turning to water", ctx do
    fill(ctx, level("powder_snow_cauldron", 3))
    creeper(ctx, <<1::128>>, 200)
    step(ctx, 1)
    assert living(ctx, <<1::128>>).fire_ticks <= 0
    assert block(ctx) == level("water_cauldron", 2)

    # One that does not burn takes nothing.
    step(ctx, 5)
    assert block(ctx) == level("water_cauldron", 2)

    creeper(ctx, <<2::128>>, 200)
    step(ctx, 1)
    assert block(ctx) == level("water_cauldron", 1)
    creeper(ctx, <<3::128>>, 200)
    step(ctx, 1)
    assert block(ctx) == Blocks.default_state("cauldron")
  end

  test "lava in a cauldron burns mobs and items, but not netherite", ctx do
    fill(ctx, Blocks.default_state("lava_cauldron"))
    creeper(ctx, <<1::128>>, 0)
    step(ctx, 1)
    assert %{fire_ticks: 300, health: %{value: 16.0}} = living(ctx, <<1::128>>)

    stick = item(ctx, "stick", 0)
    ingot = item(ctx, "netherite_ingot", 0)
    step(ctx, 3)
    assert entry(ctx, stick) == nil
    assert %{kind: :item} = entry(ctx, ingot)
  end

  test "a burning item goes out in a cauldron, and in powder snow by mob griefing", ctx do
    fill(ctx, level("water_cauldron", 3))
    stick = item(ctx, "stick", 100)
    step(ctx, 1)
    assert entry(ctx, stick).motion.fire_ticks == 0
    assert block(ctx) == level("water_cauldron", 2)

    GameRules.set(:mob_griefing, false)
    snow = Blocks.default_state("powder_snow")
    fill(ctx, snow)
    item(ctx, "stick", 100)
    step(ctx, 1)
    assert block(ctx) == snow
    GameRules.set(:mob_griefing, true)
    item(ctx, "stick", 100)
    step(ctx, 1)
    assert block(ctx) == 0
  end
end
