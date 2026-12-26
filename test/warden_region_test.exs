defmodule Valimc.WardenRegionTest do
  @moduledoc """
  A warden in a region owner (VMC-045c): it hears through the group's game
  events, what it knows is saved with it, and nothing listens without one.
  How it thinks is the `warden` stage's.
  """
  use ExUnit.Case, async: true
  alias Valimc.Data.Blocks
  alias Valimc.Entity.{Body, EntityTag, Store}
  alias Valimc.Native
  alias Valimc.TestScope
  alias Valimc.World.{GameEvents, Region}

  @warden <<45::128>>
  @cow <<46::128>>

  setup do
    nonce = System.unique_integer([:positive])
    key = {77_000 + rem(nonce, 111) * 9, 3109}
    base = Path.join(System.tmp_dir!(), "valimc-warden-#{nonce}")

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
      for x <- (x0 - 14)..(x0 + 14),
          z <- (z0 - 14)..(z0 + 14),
          into: %{},
          do: {{x, 63, z}, Blocks.default_state("stone")}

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

  defp spawn_mob(ctx, type, uuid, dx, change \\ & &1) do
    {x, z} = ctx.at
    {:ok, body} = Body.spawned("minecraft:" <> type, :command)
    record = Store.body_record(change.(body), uuid, {x + dx + 0.5, 64.0, z + 0.5})
    :ok = Region.drop_items(ctx.owner, [record])
    step(ctx, 1)
  end

  defp still(body), do: put_in(body.mob.no_ai, true)

  defp entry(ctx, uuid) do
    store = Valimc.TestRegion.section(ctx.owner).entities.store

    case Store.find(store, uuid) do
      {:ok, {_, id, _}} -> store.entries[id]
      _ -> nil
    end
  end

  defp data(ctx), do: entry(ctx, @warden).body.data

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

  defp emit(ctx, event, dx, source \\ nil) do
    {x, z} = ctx.at
    within(ctx, fn -> GameEvents.emit(event, {x + dx + 0.5, 64.0, z + 0.5}, source) end)
  end

  defp cow(ctx), do: GameEvents.source(entry(ctx, @cow))

  test "it hears one thing at a time, then nothing for two seconds", ctx do
    spawn_mob(ctx, "warden", @warden, 0)
    assert data(ctx).listener == nil
    emit(ctx, :step, 8)
    step(ctx, 1)
    assert %{current: %{}, arrives: arrives} = data(ctx).listener
    # A tick a block.
    step(ctx, 9)
    assert %{current: nil, deaf: deaf} = data(ctx).listener
    assert deaf == arrives + 40
    assert Valimc.TestBodies.memory(entry(ctx, @warden), :disturbance_location) != nil

    emit(ctx, :step, 8)
    step(ctx, 1)
    assert data(ctx).listener.current == nil
    step(ctx, 40)
    emit(ctx, :step, 8)
    step(ctx, 1)
    assert %{} = data(ctx).listener.current
  end

  test "who it hears angers it, and it keeps that through a restart", ctx do
    spawn_mob(ctx, "cow", @cow, 6, &still/1)
    spawn_mob(ctx, "warden", @warden, 0)
    emit(ctx, :step, 6, cow(ctx))
    step(ctx, 10)
    assert [{@cow, anger}] = data(ctx).suspects
    assert anger in 34..35

    # What is on its way is kept too.
    step(ctx, 40)
    emit(ctx, :step, 12, cow(ctx))
    step(ctx, 2)
    assert %{current: %{}} = data(ctx).listener
    :ok = Region.flush(elem(ctx.owner, 0))
    TestScope.kill(elem(ctx.owner, 0))
    {:ok, owner} = Valimc.TestWorld.item_owner(ctx.key)
    ctx = %{ctx | owner: owner}
    assert [{@cow, kept}] = data(ctx).suspects
    assert kept in 30..34
    step(ctx, 25)
    assert %{current: nil} = data(ctx).listener
    assert [{@cow, more}] = data(ctx).suspects
    assert more > 60
  end

  test "a mob's blow angers it, also one while it is still red from the last", ctx do
    spawn_mob(ctx, "cow", @cow, 6, &still/1)
    spawn_mob(ctx, "warden", @warden, 0)
    me = %{uuid: @cow, player: false, type: "minecraft:cow", mainhand: nil}
    me = Map.put(me, :entity_id, entry(ctx, @cow).entity.entity_id)
    {x, z} = ctx.at

    hit = %{
      source: Valimc.Living.DamageSource.new(:mob_attack),
      amount: 2.0,
      attacker: me,
      direct: me,
      position: {x + 6.5, 64.0, z + 0.5}
    }

    blow = fn ->
      %{native: ref, entity: %{entity_id: id}} = entry(ctx, @warden)

      {:ok, {{hurt, true}, _, _}} =
        within(ctx, fn -> Native.mob_section_hit(ref, id, hit, nil) end)

      step(ctx, 1)
      [{@cow, anger}] = data(ctx).suspects
      {hurt, anger}
    end

    assert {true, first} = blow.()
    assert {false, second} = blow.()
    assert second > first
  end

  test "`/data` reads and sets whom it is angry at" do
    {:ok, body} = Body.new("minecraft:warden")
    tag = {:compound, %{"uuid" => {:int_array, @cow}, "anger" => {:int, 70}}}
    anger = {:compound, %{"suspects" => Valimc.Data.NBT.list([tag])}}

    assert {%{data: %{suspects: [{@cow, 70}]}}, _} =
             EntityTag.read("minecraft:warden", %{"anger" => anger})

    body = put_in(body.data.suspects, [{@cow, 70}])
    assert EntityTag.write(body)["anger"] == anger
  end

  test "it listens only while it is there, and nobody else does", ctx do
    refute within(ctx, &GameEvents.listening?/0)
    spawn_mob(ctx, "cow", @cow, 6, &still/1)
    refute within(ctx, &GameEvents.listening?/0)
    spawn_mob(ctx, "warden", @warden, 0, &still/1)
    step(ctx, 1)
    assert within(ctx, &GameEvents.listening?/0)
    # Without AI it hears nothing (`isNoAi`).
    emit(ctx, :step, 6, cow(ctx))
    step(ctx, 1)
    assert data(ctx).listener == nil
    Region.kill_entities(ctx.owner, [@warden])
    step(ctx, 45)
    assert entry(ctx, @warden) == nil
    refute within(ctx, &GameEvents.listening?/0)
  end
end
