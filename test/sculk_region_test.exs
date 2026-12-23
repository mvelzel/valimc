defmodule Valimc.SculkRegionTest do
  @moduledoc """
  Sculk that listens, in a region owner (VMC-051e): events raised in the group
  reach sensors, calibrated sensors, shriekers and catalysts across section
  lines, silence when nothing can hear, and block entities that keep it all.
  How a listener picks and what the rules do is the `vibrations` stage's.
  """
  use ExUnit.Case, async: true
  alias Valimc.Data.{Blocks, NBT}
  alias Valimc.Entity.{Body, Store}
  alias Valimc.TestScope
  alias Valimc.World.{GameEvents, Region}

  setup do
    nonce = System.unique_integer([:positive])
    key = {76_000 + rem(nonce, 111) * 9, 3103}
    base = Path.join(System.tmp_dir!(), "valimc-sculk-#{nonce}")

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
      for x <- (x0 - 12)..(x0 + 12),
          z <- (z0 - 12)..(z0 + 12),
          into: %{},
          do: {{x, 63, z}, b("stone")}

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

  defp b(name, properties \\ %{}), do: Blocks.state(name, properties)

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
    {Blocks.name(Blocks.block_id(state)), Map.new(Blocks.properties(state))}
  end

  defp entries(ctx), do: Map.values(Valimc.TestRegion.section(ctx.owner).entities.store.entries)

  defp mob(type, at) do
    {:ok, body} = Body.new("minecraft:" <> type)
    body = %{body | mob: %{body.mob | no_ai: true}}
    Store.body_record(body, :crypto.strong_rand_bytes(16), at)
  end

  # Run in the group's process, as everything that raises an event does.
  defp within(ctx, fun) do
    {pid, _} = ctx.owner
    test = self()

    :sys.replace_state(pid, fn state ->
      send(test, {:within, fun.()})
      state
    end)

    assert_receive {:within, result}
    result
  end

  defp emit(ctx, event, at, source \\ nil, block \\ nil),
    do: within(ctx, fn -> GameEvents.emit(event, at, source, block) end)

  defp tag(ctx, position) do
    section = Valimc.TestRegion.section(ctx.owner)
    {:ok, {:compound, fields}} = NBT.read(section.block_entities.entries[position].nbt)
    fields
  end

  test "a sensor hears what happens near it, powers and rests", ctx do
    {x, z} = ctx.at
    set(ctx, %{{x, 64, z} => b("sculk_sensor"), {x + 1, 64, z} => b("redstone_wire")})
    step(ctx, 1)
    emit(ctx, :entity_place, {x + 5.5, 64.0, z + 0.5})
    # Chosen the next tick, then a tick a block.
    step(ctx, 4)
    assert {_, %{"sculk_sensor_phase" => "inactive"}} = get(ctx, {x, 64, z})
    step(ctx, 1)
    assert {_, %{"sculk_sensor_phase" => "active", "power" => power}} = get(ctx, {x, 64, z})
    assert power == "6"
    assert {_, %{"power" => "6"}} = get(ctx, {x + 1, 64, z})
    step(ctx, 30)
    assert {_, %{"sculk_sensor_phase" => "cooldown", "power" => "0"}} = get(ctx, {x, 64, z})
    assert {_, %{"power" => "0"}} = get(ctx, {x + 1, 64, z})
    step(ctx, 10)
    assert {_, %{"sculk_sensor_phase" => "inactive"}} = get(ctx, {x, 64, z})
    assert tag(ctx, {x, 64, z})["last_vibration_frequency"] == {:int, 14}
  end

  test "nothing is kept of an event no listener is near", ctx do
    {x, z} = ctx.at
    refute within(ctx, &GameEvents.listening?/0)

    assert within(ctx, fn -> GameEvents.emit(:step, {x, 64.0, z}, fn -> raise "asked" end) end) ==
             :ok

    set(ctx, %{{x, 64, z} => b("sculk_sensor")})
    step(ctx, 1)
    assert within(ctx, &GameEvents.listening?/0)
    emit(ctx, :step, {x + 40.0, 64.0, z}, fn -> raise "asked" end)
    emit(ctx, :step, {x + 9.0, 64.0, z}, fn -> raise "asked" end)
    assert within(ctx, &GameEvents.take/0) == []
    set(ctx, %{{x, 64, z} => b("air")})
    step(ctx, 1)
    refute within(ctx, &GameEvents.listening?/0)
  end

  test "a calibrated sensor hears what the signal at its back names", ctx do
    {x, z} = ctx.at
    # Facing north: its back is to the south, where a block of redstone gives 15.
    set(ctx, %{
      {x, 64, z} => b("calibrated_sculk_sensor", %{"facing" => "north"}),
      {x, 64, z + 1} => b("redstone_block")
    })

    step(ctx, 1)
    emit(ctx, :entity_place, {x + 3.5, 64.0, z + 0.5})
    step(ctx, 6)
    assert {_, %{"sculk_sensor_phase" => "inactive"}} = get(ctx, {x, 64, z})
    emit(ctx, :explode, {x + 3.5, 64.0, z + 0.5})
    step(ctx, 4)
    assert {_, %{"sculk_sensor_phase" => "active"}} = get(ctx, {x, 64, z})
  end

  test "a vibration on its way outlives a restart", ctx do
    {x, z} = ctx.at
    set(ctx, %{{x, 64, z} => b("sculk_sensor")})
    step(ctx, 1)
    emit(ctx, :entity_place, {x + 7.5, 64.0, z + 0.5})
    step(ctx, 3)
    {:compound, listener} = tag(ctx, {x, 64, z})["listener"]
    refute is_map_key(listener, "event")

    # What is on its way is written as the section is saved.
    step(ctx, 1)
    :ok = Region.flush(elem(ctx.owner, 0))
    TestScope.kill(elem(ctx.owner, 0))
    {:ok, owner} = Valimc.TestWorld.item_owner(ctx.key)
    ctx = %{ctx | owner: owner}
    step(ctx, 10)
    assert {_, %{"sculk_sensor_phase" => "active"}} = get(ctx, {x, 64, z})
  end

  test "a shrieker answers a player alone", ctx do
    {x, z} = ctx.at
    set(ctx, %{{x, 64, z} => b("sculk_shrieker", %{"can_summon" => "true"})})
    step(ctx, 1)
    emit(ctx, :sculk_sensor_tendrils_clicking, {x + 1.5, 64.0, z + 0.5})
    step(ctx, 5)
    assert {_, %{"shrieking" => "false"}} = get(ctx, {x, 64, z})
  end

  test "a catalyst takes the experience of what dies near it and spreads", ctx do
    {x, z} = ctx.at
    set(ctx, %{{x, 63, z} => b("sculk_catalyst")})
    step(ctx, 1)
    :ok = Region.drop_items(ctx.owner, [mob("iron_golem", {x + 6.5, 64.0, z + 0.5})])
    :ok = Region.drop_items(ctx.owner, [mob("zombie", {x + 3.5, 64.0, z + 0.5})])
    :ok = Region.drop_items(ctx.owner, [mob("zombie", {x + 20.5, 64.0, z + 0.5})])
    step(ctx, 1)
    zombies = for %{body: %{type: "minecraft:zombie"}, entity: e} <- entries(ctx), do: e.uuid
    Region.kill_entities(ctx.owner, zombies)
    step(ctx, 1)
    assert {_, %{"bloom" => "true"}} = get(ctx, {x, 63, z})
    # The one out of its reach leaves its orbs.
    orbs = for %{kind: :orb, entity: e} <- entries(ctx), do: e.x
    assert Enum.all?(orbs, &(&1 > x + 10))
    step(ctx, 60)

    sculk =
      for dx <- -8..8,
          dz <- -8..8,
          at = {x + dx, 63, z + dz},
          {"sculk", _} <- [get(ctx, at)],
          do: at

    assert sculk != []
    assert {_, %{"bloom" => "false"}} = get(ctx, {x, 63, z})
    assert {:list, {:end, []}} = tag(ctx, {x, 63, z})["cursors"]
  end

  test "one that moves hears what is near it, until it leaves", ctx do
    {x, z} = ctx.at

    within(ctx, fn ->
      GameEvents.listen(:warden, {x + 0.5, 64.0, z + 0.5}, 16)
      GameEvents.emit(:step, {x + 10.0, 64.0, z + 0.5})
      GameEvents.emit(:eat, {x + 18.0, 64.0, z + 0.5})
    end)

    step(ctx, 1)
    assert [%{event: :step, by: [:warden]}] = within(ctx, fn -> GameEvents.heard(:warden) end)
    assert within(ctx, fn -> GameEvents.heard(:warden) end) == []

    # Two sections on it hears there, and no longer here.
    within(ctx, fn ->
      GameEvents.listen(:warden, {x + 40.0, 64.0, z + 0.5}, 16)
      GameEvents.emit(:step, {x + 10.0, 64.0, z + 0.5})
      GameEvents.emit(:eat, {x + 41.0, 64.0, z + 0.5})
    end)

    step(ctx, 1)
    assert [%{event: :eat}] = within(ctx, fn -> GameEvents.heard(:warden) end)
    within(ctx, fn -> GameEvents.unlisten(:warden) end)
    refute within(ctx, &GameEvents.listening?/0)
  end
end
