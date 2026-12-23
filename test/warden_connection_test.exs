defmodule Valimc.WardenConnectionTest do
  @moduledoc """
  A warden and a player, over a connection (VMC-045c): a shrieker's fourth
  warning brings one out of the ground, its boom hurts and pushes whom it
  cannot reach, and its blow puts a shield on its cooldown.
  """
  use ExUnit.Case, async: false
  @moduletag :tcp

  alias Valimc.Data.{Blocks, EffectTypes}
  alias Valimc.Entity.{Body, Store}
  alias Valimc.Menus.Inventory
  alias Valimc.Player.{Abilities, Food, GameMode, Storage}
  alias Valimc.Protocol.{ItemStack, Wire}
  alias Valimc.{TestBlocks, TestConn, TestPlayer, TestWait}
  alias Valimc.TestClient, as: Client
  alias Valimc.World.{GameEvents, Region}

  @warden "minecraft:warden"

  setup do
    ctx = TestPlayer.scope("Warden", {148_000, 991}, survival: {2, false})
    Valimc.TestScope.isolate(Valimc.TestScope.neighborhood(ctx.key), item_simulation: true)
    TestPlayer.tick_rate(200)

    player = %{
      x: ctx.pose.x,
      y: 64.0,
      z: ctx.pose.z,
      yaw: 0.0,
      pitch: 0.0,
      game_mode: GameMode.new(:survival),
      abilities: Abilities.for_mode(:survival),
      motion: %Valimc.Player.Motion{on_ground: true},
      living: %Valimc.Living{},
      last_death: nil,
      food: %Food{}
    }

    TestPlayer.save(ctx, player, %Inventory{slots: %{45 => ItemStack.new("shield")}})
    {client, pid} = TestPlayer.login(ctx)
    Map.merge(ctx, %{client: client, pid: pid, at: {floor(ctx.pose.x), 64, floor(ctx.pose.z)}})
  end

  defp warden(ctx) do
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)

    Enum.find_value(Valimc.TestRegion.section(owner).entities.store.entries, fn
      {_, %{body: %{type: @warden}} = entry} -> entry
      _ -> nil
    end)
  end

  # One that knows the player already, `dz` blocks before it.
  defp angry(ctx, dz) do
    {:ok, body} = Body.spawned(@warden, :command)
    body = put_in(body.data.suspects, [{ctx.uuid, 150}])
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)

    :ok =
      Region.drop_items(owner, [
        Store.body_record(body, <<45::128>>, {ctx.pose.x, 64.0, ctx.pose.z + dz})
      ])

    TestWait.until(fn -> warden(ctx) end)
  end

  test "a shrieker's fourth warning brings a warden out of the ground", ctx do
    {x, y, z} = ctx.at
    shrieker = Blocks.state("sculk_shrieker", %{"can_summon" => "true"})
    :ok = TestBlocks.set({x + 3, y, z}, shrieker)
    test = self()
    host = Storage.host(ctx.uuid)

    within = fn fun ->
      :sys.replace_state(host, fn state ->
        send(test, {:did, fun.()})
        state
      end)
    end

    TestWait.until(fn ->
      within.(&GameEvents.listening?/0)
      assert_receive {:did, listening}
      listening
    end)

    TestConn.replace(ctx.pid, fn state ->
      put_in(state.player[:warnings], %{level: 3, since: 0, cooldown: 0})
    end)

    source = Valimc.Player.Noise.source(TestConn.state(ctx.pid).player)

    within.(fn ->
      GameEvents.emit(:sculk_sensor_tendrils_clicking, {x + 1.5, 64.0, z + 0.5}, source)
    end)

    %{entity: e} = TestWait.until(fn -> warden(ctx) end)
    assert abs(e.x - x - 3.5) <= 5 and abs(e.z - z - 0.5) <= 5 and e.y == 64.0
    assert TestConn.state(ctx.pid).player.warnings.level == 4
    # Its spawn tells the client to play its emerging (`getAddEntityPacket`).
    assert spawn_data(ctx.client, e.entity_id) == 1
    darkness = EffectTypes.id("darkness")
    TestWait.until(fn -> TestPlayer.living(ctx.pid).effects[darkness] end)
    TestWait.until(fn -> warden(ctx).body.data.pose == :emerging end)
    TestWait.until(fn -> warden(ctx).body.data.pose != :emerging end, 30_000)
  end

  defp spawn_data(client, id) do
    {body, client} = Client.await(client, :play, "add_entity")

    case Wire.take_varint(body) do
      {^id, <<_uuid::binary-16, rest::binary>>} ->
        {_type, <<_at::binary-24, rest::binary>>} = Wire.take_varint(rest)
        {data, _} = Wire.take_varint(after_motion(rest))
        data

      _ ->
        spawn_data(client, id)
    end
  end

  # A still body's motion is one zero byte, a slow one's six; then its angles.
  defp after_motion(<<0, _angles::binary-3, rest::binary>>), do: rest
  defp after_motion(<<_motion::binary-6, _angles::binary-3, rest::binary>>), do: rest

  test "whom it cannot reach it booms at", ctx do
    {x, y, z} = ctx.at

    # Walled in: nothing sees or reaches the player.
    for dx <- -1..1, dy <- 0..2, dz <- -1..1, {dx, dz} != {0, 0} or dy == 2 do
      :ok = TestBlocks.set({x + dx, y + dy, z + dz}, Blocks.default_state("obsidian"))
    end

    angry(ctx, 8)
    TestWait.until(fn -> TestPlayer.living(ctx.pid).health.value < 20.0 end, 60_000)
    assert TestPlayer.living(ctx.pid).health.value == 10.0
  end

  test "its blow disables a shield for five seconds", ctx do
    Client.send_packet(ctx.client, :play, "use_item", [
      Wire.varint(1),
      Wire.varint(1),
      <<0.0::float-32, 0.0::float-32>>
    ])

    TestWait.until(fn -> TestConn.state(ctx.pid).active_use != nil end)
    # A shield blocks from its fifth tick, which the client's ticks count.
    TestPlayer.ticks(ctx.pid, 6)
    angry(ctx, 4)
    # Its next blow comes soon after: what the client was told tells it.
    {payload, _} = Client.await(ctx.client, :play, "cooldown", 20_000)
    assert payload == IO.iodata_to_binary([Wire.string("minecraft:shield"), Wire.varint(100)])
  end
end
