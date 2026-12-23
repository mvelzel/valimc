defmodule Valimc.GlidingConnectionTest do
  @moduledoc """
  Gliding with an elytra over a connection (VMC-046e): starting, flying,
  wear, rockets, walls and landing. The arithmetic is the `glide` stage's.
  """
  use ExUnit.Case, async: false
  @moduletag :tcp

  alias Valimc.Menus.Inventory
  alias Valimc.Player.{Gliding, Input, Statistics}
  alias Valimc.Protocol.{ItemStack, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.{TestBlocks, TestConn, TestPlayer, TestWait}
  alias Valimc.World.{GameEvents, Region}

  @chest 6
  # `ServerboundPlayerCommandPacket.Action.START_FALL_FLYING`.
  @start_gliding 6

  setup do
    ctx = TestPlayer.scope("Gliding", {181_000, 1033}, survival: {2, false})
    Valimc.TestScope.isolate(Valimc.TestScope.neighborhood(ctx.key), item_simulation: true)
    ctx
  end

  # A player 40 blocks up, gliding when it left if `gliding`.
  defp join(ctx, slots, gliding) do
    player = %{
      living: %Valimc.Living{},
      x: ctx.pose.x,
      y: 104.0,
      z: ctx.pose.z,
      yaw: 0.0,
      pitch: 10.0,
      game_mode: Valimc.Player.GameMode.new(:survival),
      abilities: Valimc.Player.Abilities.for_mode(:survival),
      motion: %Valimc.Player.Motion{},
      input: Gliding.set(%Input{}, gliding),
      last_death: nil,
      food: %Valimc.Player.Food{}
    }

    TestPlayer.save(ctx, player, %Inventory{slots: slots})
    {client, pid} = TestPlayer.login(ctx)
    %{client: client, pid: pid, key: ctx.key}
  end

  defp state(player), do: TestPlayer.state(player.pid)
  defp gliding?(player), do: Gliding.gliding?(state(player).player)

  defp start(player) do
    Client.send_packet(player.client, :play, "player_command", [
      Wire.varint(state(player).player.entity_id),
      Wire.varint(@start_gliding),
      Wire.varint(0)
    ])

    %{player | client: Client.sync(player.client)}
  end

  defp use_item(player) do
    Client.send_packet(player.client, :play, "use_item", [
      Wire.varint(0),
      Wire.varint(1),
      <<0.0::float-32, 10.0::float-32>>
    ])

    %{player | client: Client.sync(player.client)}
  end

  defp move(player, {x, y, z}, ground) do
    at = <<x::float-64, y::float-64, z::float-64, if(ground, do: 1, else: 0)>>
    Client.send_packet(player.client, :play, "move_player_pos", at)
    Client.send_packet(player.client, :play, "client_tick_end", <<>>)
    player = %{player | client: Client.sync(player.client)}
    TestPlayer.tick(player.pid)
    player
  end

  # The client flies as the server reckons it, a move a tick.
  defp fly(player, ticks) do
    player =
      Enum.reduce(1..ticks, player, fn _, player ->
        %{x: x, y: y, z: z, motion: %{velocity: {vx, vy, vz}}} = state(player).player
        move(player, {x + vx, y + vy, z + vz}, false)
      end)

    refute state(player).teleport_pending
    player
  end

  defp speed(player) do
    {x, _, z} = state(player).player.motion.velocity
    :math.sqrt(x * x + z * z)
  end

  # In the process of the player's group, where all that listens is.
  defp within(ctx, fun) do
    test = self()

    :sys.replace_state(Valimc.Player.Storage.host(ctx.uuid), fn state ->
      send(test, {:within, fun.()})
      state
    end)

    assert_receive {:within, result}
    result
  end

  defp rocket(player, uuid), do: Enum.find(rockets(player), &(&1.entity.uuid == uuid))

  defp rockets(player) do
    {rx, rz} = player.key

    for key <- Valimc.TestScope.neighborhood({rx, rz}),
        {:ok, owner} <- [Valimc.TestWorld.owner(key)],
        {_, %{body: %{type: "minecraft:firework_rocket"}} = entry} <-
          Valimc.TestRegion.section(owner).entities.store.entries,
        do: entry
  end

  test "an elytra starts in the air, carries, wears and ends on the ground", ctx do
    player = join(ctx, %{@chest => ItemStack.new("elytra")}, false)

    # On the ground it does not start, and the client hears that.
    TestConn.replace(player.pid, &put_in(&1.player.motion.on_ground, true))
    player = start(player)
    refute gliding?(player)

    TestConn.replace(player.pid, &put_in(&1.player.motion.on_ground, false))
    player = start(player)
    assert gliding?(player)

    # Asked again it ends, as vanilla ends it.
    player = start(player)
    refute gliding?(player)
    player = start(player)

    before = Statistics.get(state(player), :aviate_one_cm)
    at = {ctx.pose.x, 104.0, ctx.pose.z}
    within(ctx, fn -> GameEvents.listen(:ear, at, 32) end)
    player = fly(player, 12)
    # Heard every ten ticks (VMC-051e).
    TestWait.until(fn ->
      match?([%{event: :elytra_glide}], within(ctx, fn -> GameEvents.heard(:ear) end))
    end)

    player = fly(player, 33)
    flown = state(player)
    assert flown.player.pose == :fall_flying
    assert gliding?(player)
    assert Statistics.get(flown, :aviate_one_cm) > before
    # Two seconds of flight wore it twice.
    assert ItemStack.component(flown.inventory.slots[@chest], "minecraft:damage") == 2
    assert Valimc.Player.State.capture(flown.player, flown.inventory).gliding

    %{x: x, y: y, z: z} = flown.player
    player = move(player, {x, y, z}, true)
    refute gliding?(player)
    assert state(player).player.pose == :standing
  end

  test "a rocket pushes who comes back gliding, burns out and hurts by its bursts", ctx do
    burst = Valimc.Entity.FireworkRocket.celebration(3, 0)

    player =
      join(ctx, %{@chest => ItemStack.new("elytra"), 36 => %{burst | count: 3}}, true)

    assert gliding?(player)
    player = fly(player, 5)
    slow = speed(player)

    # The world's ticks burn it out, which on a busy host may be before it is
    # looked at: they crawl until then.
    TestPlayer.tick_rate(1)
    player = use_item(player)
    assert state(player).inventory.slots[36].count == 2
    assert [{uuid, left}] = state(player).player.rockets
    me = state(player).player.uuid
    assert %{body: %{data: %{attached: %{uuid: ^me}}}} = rocket(player, uuid)
    player = fly(player, 8)
    assert speed(player) > max(slow, 1.0)
    assert [{^uuid, now}] = state(player).player.rockets
    assert now == left - 8
    TestPlayer.tick_rate(20)

    # Its one burst takes 7 of who it pushed.
    TestWait.until(fn -> rocket(player, uuid) == nil end)
    TestWait.until(fn -> state(player).player.living.health.value == 13.0 end)
    TestWait.until(fn -> Gliding.rockets(state(player).player) == 0 end)
  end

  test "a wall hurts who flies into it", ctx do
    player = join(ctx, %{@chest => ItemStack.new("elytra")}, true)
    %{x: x, y: y, z: z} = state(player).player
    {x, y, z} = {floor(x), floor(y), floor(z)}

    for dx <- -1..1,
        dy <- -2..2,
        do: TestBlocks.set({x + dx, y + dy, z + 2}, Valimc.Data.Blocks.default_state("stone"))

    :ok = TestConn.set_velocity(player.pid, {0.0, 0.0, 1.9})
    TestPlayer.tick(player.pid)
    assert state(player).player.living.health.value < 20.0
    assert gliding?(player)
  end

  # VMC-043j3.
  test "a rocket used in flight lets go of the animals the player leads", ctx do
    slots = %{@chest => ItemStack.new("elytra"), 36 => ItemStack.new("firework_rocket", 2)}
    player = join(ctx, slots, false)
    %{x: x, y: y, z: z, uuid: uuid, entity_id: id} = state(player).player
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    {:ok, body} = Valimc.Entity.Body.spawned("minecraft:cow", :command)
    body = %{body | mob: %{body.mob | no_ai: true}}
    cow = :crypto.strong_rand_bytes(16)
    at = {x + 1.0, y - 3.0, z}
    :ok = Region.drop_items(owner, [Valimc.Entity.Store.body_record(body, cow, at)])
    holder = %{id: id, x: x, y: y, z: z, width: 0.6, height: 1.8}
    lead = ItemStack.new("lead")
    request = %{item: lead, infinite: false, player: uuid, sneaking: false, holder: holder}
    assert {:ok, %{hand: {:use, 1}}} = Region.interact_entity(owner, cow, request)

    leash = fn ->
      entries = Valimc.TestRegion.section(owner).entities.store.entries
      [entry] = for {_, %{kind: :mob} = entry} <- entries, do: entry
      Valimc.TestBodies.body(entry).mob.leash
    end

    assert %{holder: {:player, ^uuid}} = leash.()
    player = use_item(player)
    assert %{holder: {:player, ^uuid}} = leash.()
    player = player |> start() |> use_item()
    assert [_] = rockets(player)
    assert leash.() == nil
    lead = lead.item_id
    entries = Valimc.TestRegion.section(owner).entities.store.entries
    assert [_] = for({_, %{kind: :item, stack: %{item_id: ^lead}} = e} <- entries, do: e)
  end

  test "a rocket used on a block goes up from it", ctx do
    player = join(ctx, %{36 => ItemStack.new("firework_rocket", 2)}, false)
    %{x: x, y: y, z: z} = state(player).player
    {x, y, z} = cell = {floor(x) + 1, floor(y), floor(z)}
    TestBlocks.set(cell, Valimc.Data.Blocks.default_state("stone"))

    # On foot a use in the air does nothing.
    player = use_item(player)
    assert state(player).inventory.slots[36].count == 2

    Client.send_packet(player.client, :play, "use_item_on", [
      Wire.varint(0),
      Wire.position({x, y, z}),
      <<1, 0.5::float-32, 1.0::float-32, 0.5::float-32, 0, 0>>,
      Wire.varint(1)
    ])

    player = %{player | client: Client.sync(player.client)}
    assert state(player).inventory.slots[36].count == 1
    assert [%{entity: %{y: up}, body: %{data: %{attached: nil}}}] = rockets(player)
    assert up > y + 1.0
  end
end
