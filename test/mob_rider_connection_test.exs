defmodule Valimc.MobRiderConnectionTest do
  @moduledoc """
  A player on a horse over the wire (VMC-046c2): it gets on a saddled one,
  drives it over a section border, is put back when it moves too far, falls
  and jumps with it, gets off beside it and takes it out of the game and
  back; a wild one throws its rider off or is tamed by it, with the horse's
  effects shown to who rides it.
  """
  use ExUnit.Case, async: false
  @moduletag :tcp
  @moduletag timeout: 180_000
  alias Valimc.Entity.{Body, EntityTag, Store}
  alias Valimc.Player.Statistics
  alias Valimc.Protocol.Wire
  alias Valimc.TestClient, as: Client
  alias Valimc.{TestConn, TestPlayer, TestScope, TestWait, TestWorld}
  alias Valimc.World.Region

  @horse <<46::128>>
  # `ServerboundPlayerCommandPacket.Action.START_RIDING_JUMP`
  @jump 3

  setup do
    ctx = TestPlayer.scope("Rider", {52_000, 960}, cleanup_radius: 2, survival: {2, false})
    {rx, rz} = ctx.key
    TestScope.isolate(TestScope.neighborhood(ctx.key, 2), item_simulation: true)

    pose =
      Map.merge(ctx.pose, %{
        x: rx * 128 + 124.5,
        z: rz * 128 + 40.5,
        game_mode: Valimc.Player.GameMode.new(:survival),
        abilities: Valimc.Player.Abilities.for_mode(:survival)
      })

    TestPlayer.save(ctx, pose, Valimc.Menus.Inventory.new())
    ctx = Map.merge(ctx, %{pose: pose, east: {rx + 1, rz}})

    TestWait.until(fn ->
      owners = for x <- rx..(rx + 1), z <- (rz - 1)..rz, do: TestWorld.owner({x, z})
      match?([_], Enum.uniq(for {:ok, {pid, _}} <- owners, do: pid))
    end)

    ctx
  end

  defp horse(ctx, type, at, data) do
    {:ok, body} = Body.new(type)
    {patch, left} = EntityTag.read(type, data)
    true = left == %{}
    {:ok, owner} = TestWorld.owner(ctx.key)
    record = Store.body_record(EntityTag.apply(body, patch), @horse, at)
    :ok = Region.drop_items(owner, [record])
    TestWait.until(fn -> entry(ctx.key) end).entity.entity_id
  end

  defp saddle,
    do:
      {:compound,
       %{"saddle" => {:compound, %{"id" => {:string, "minecraft:saddle"}, "count" => {:int, 1}}}}}

  defp entry(key) do
    with {:ok, {pid, _}} <- TestWorld.existing_owner(key),
         %{sections: %{^key => %{resource: %{entities: %{store: store}}}}} <- :sys.get_state(pid),
         {:ok, {_, id, _}} <- Store.find(store, @horse) do
      store.entries[id]
    else
      _ -> nil
    end
  catch
    :exit, _ -> nil
  end

  defp player(pid), do: TestConn.state(pid).player

  defp drive(client, {x, y, z}, ground \\ 1) do
    move = <<x::float-64, y::float-64, z::float-64, -90.0::float-32, 20.0::float-32, ground>>

    client
    |> Client.send_packet(:play, "move_vehicle", move)
    |> Client.send_packet(:play, "client_tick_end", <<>>)
  end

  defp mount(client, pid, id) do
    client |> interact(id) |> seated(pid)
  end

  defp interact(client, id),
    do: Client.send_packet(client, :play, "interact", [Wire.varint(id), Wire.varint(0), <<0, 0>>])

  defp seated(client, pid) do
    TestWait.until(fn -> player(pid)[:vehicle] end)
    client = Client.barrier(client)
    TestWait.until(fn -> not TestConn.state(pid).teleport_pending end)
    client
  end

  test "a saddled horse goes where its rider says, jumps, and leaves the game with it", ctx do
    {client, pid} = TestPlayer.login(ctx)
    {hx, hz} = {ctx.pose.x + 2.0, ctx.pose.z}

    id =
      horse(ctx, "minecraft:horse", {hx, 64.0, hz}, %{
        "Tame" => {:byte, 1},
        "equipment" => saddle()
      })

    client = mount(client, pid, id)
    me = player(pid).entity_id
    assert %{type: "minecraft:horse", passengers: [^me]} = player(pid).vehicle
    assert_in_delta player(pid).y, 64.0 + 1.44375 - 0.6, 1.0e-4
    assert [{_, ^me, :player}] = entry(ctx.key).body.players

    # Over the border, a third of a block a tick, looking there and half as
    # far down as its rider.
    look = <<-90.0::float-32, 20.0::float-32, 0>>
    Client.send_packet(client, :play, "move_player_rot", look)
    TestWait.until(fn -> player(pid).yaw == -90.0 end)

    client =
      Enum.reduce(1..12, client, fn i, client ->
        Process.sleep(20)
        drive(client, {hx + i * 0.3, 64.0, hz})
      end)

    TestWait.until(fn -> match?(%{entity: %{x: x}} when x == hx + 12 * 0.3, entry(ctx.east)) end)
    assert entry(ctx.key) == nil
    assert %{body: %{yaw: -90.0, players: [{_, ^me, :player}]}} = entry(ctx.east)
    TestWait.until(fn -> player(pid).vehicle.key == ctx.east end)
    TestWait.until(fn -> abs(entry(ctx.east).body.pitch - 10.0) < 1.0e-6 end)
    TestPlayer.tick(pid)
    assert Statistics.get(TestConn.state(pid), :horse_one_cm) in 340..365

    # Fifteen blocks in a tick: back to where it is.
    drive(client, {hx + 20.0, 64.0, hz})
    {back, client} = Client.await(client, :play, "move_vehicle")
    assert <<x::float-64, 64.0::float-64, ^hz::float-64, _::binary>> = back
    assert x == hx + 12 * 0.3

    # It rears as its rider makes it jump, and both take the fall.
    jump = [Wire.varint(me), Wire.varint(@jump), Wire.varint(80)]
    Client.send_packet(client, :play, "player_command", jump)
    TestWait.until(fn -> entry(ctx.east).body.data.standing end)
    client = drive(client, {x, 72.9, hz}, 0)
    Process.sleep(60)
    client = Enum.reduce([70.0, 67.0], client, fn y, c -> drive(c, {x, y, hz}, 0) end)
    client = drive(client, {x, 64.0, hz}, 1)
    TestWait.until(fn -> player(pid).living.health.value < 20.0 end)

    # It leaves the world with its player and comes back with it.
    Client.close(client)
    TestWait.until(fn -> Registry.lookup(Valimc.PlayerRegistry, ctx.uuid) == [] end)
    assert entry(ctx.east) == nil
    {client, pid} = TestPlayer.login(ctx)
    TestPlayer.tick(pid)
    TestWait.until(fn -> player(pid)[:vehicle] end)
    assert %{body: %{data: %{tame: true}, players: [_]}} = entry(ctx.east)
    client = Client.barrier(client)
    TestWait.until(fn -> not TestConn.state(pid).teleport_pending end)

    # Sneaking gets it off on its right hand's side: the horse looks east.
    Client.send_packet(client, :play, "player_input", <<32>>)
    TestWait.until(fn -> player(pid).vehicle == nil end)
    assert entry(ctx.east).body.players == []
    off = player(pid)
    assert_in_delta off.x, x, 1.0e-4
    assert_in_delta off.z, hz + (1.396484375 + 0.6) / 2, 1.0e-4
    assert off.y == 64.0
  end

  test "a wild horse throws its rider off, and is tamed by its temper", ctx do
    {client, pid} = TestPlayer.login(ctx)
    at = {ctx.pose.x - 4.0, 64.0, ctx.pose.z}
    speed = {:compound, %{"id" => {:string, "minecraft:speed"}, "duration" => {:int, 9999}}}
    effects = Valimc.Data.NBT.list([speed])
    id = horse(ctx, "minecraft:donkey", at, %{"active_effects" => effects})
    {effect, client} = client |> interact(id) |> Client.await(:play, "update_mob_effect")
    assert {^id, _} = Wire.take_varint(effect)
    client = seated(client, pid)

    # A temper of 0 never tames; it betters by five as it throws.
    TestWait.until(fn -> player(pid).vehicle == nil end, 60_000)
    assert %{body: %{data: %{tame: false, temper: 5}, players: []}} = entry(ctx.key)
    {gone, client} = Client.await(client, :play, "remove_mob_effect")
    assert {^id, _} = Wire.take_varint(gone)
    Client.close(client)
  end

  test "a horse at the end of its temper is tamed by its rider", ctx do
    {client, pid} = TestPlayer.login(ctx)
    at = {ctx.pose.x - 4.0, 64.0, ctx.pose.z}
    id = horse(ctx, "minecraft:mule", at, %{"Temper" => {:int, 100}})
    client = mount(client, pid, id)
    TestWait.until(fn -> entry(ctx.key).body.data.tame end, 60_000)
    assert entry(ctx.key).body.data.owner == ctx.uuid
    assert player(pid).vehicle.uuid == @horse

    # Dead, it leaves its rider where it sat, a little higher where the blow
    # made it rear (one in three, `hurtServer`).
    source = Valimc.Living.DamageSource.new(:generic_kill)
    {:ok, owner} = TestWorld.existing_owner(ctx.key)
    {:ok, _} = Region.hurt_entity(owner, @horse, %{source: source, amount: 500.0, attacker: nil})

    %{y: sat} = player(pid)
    TestWait.until(fn -> player(pid).vehicle == nil end)
    assert sat > 64.5
    assert_in_delta player(pid).y, sat, 0.1501
    Client.close(client)
  end
end
