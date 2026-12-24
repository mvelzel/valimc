defmodule Valimc.PlayerNoiseConnectionTest do
  @moduledoc """
  What a player at work sounds like (VMC-051e), over a connection: the game
  events of its moves and uses reach a listener with it as their source, a
  shrieker warns and darkens it, and a catalyst takes what it leaves behind.
  """
  use ExUnit.Case, async: false
  @moduletag :tcp

  alias Valimc.Data.{Blocks, EffectTypes}
  alias Valimc.Menus.Inventory
  alias Valimc.Player.{Abilities, Food, GameMode, Storage}
  alias Valimc.Protocol.{Data, ItemStack, ItemTypes, Wire}
  alias Valimc.{TestBlocks, TestConn, TestPlayer, TestWait}
  alias Valimc.TestClient, as: Client
  alias Valimc.World.GameEvents

  setup do
    ctx = TestPlayer.scope("Noise", {139_000, 991}, survival: {0, false})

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
      food: %Food{level: 10, saturation: 0.0}
    }

    slots = %{36 => ItemStack.new("chest"), 37 => ItemStack.new("golden_apple", 2)}
    TestPlayer.save(ctx, player, %Inventory{slots: slots})
    {client, pid} = TestPlayer.login(ctx)
    Map.merge(ctx, %{client: client, pid: pid, at: {floor(ctx.pose.x), 64, floor(ctx.pose.z)}})
  end

  # In the process of the player's group, where all that listens is.
  defp within(ctx, fun) do
    test = self()

    :sys.replace_state(Storage.host(ctx.uuid), fn state ->
      send(test, {:within, fun.()})
      state
    end)

    assert_receive {:within, result}
    result
  end

  defp listen(ctx),
    do: within(ctx, fn -> GameEvents.listen(:ear, {ctx.pose.x, 64.0, ctx.pose.z}, 32) end)

  # All that is heard of the player until `event` is.
  defp until(ctx, event) do
    TestWait.until(fn ->
      heard = Process.get(:heard, []) ++ within(ctx, fn -> GameEvents.heard(:ear) end)
      Process.put(:heard, heard)

      if Enum.any?(heard, &(&1.event == event)) do
        Process.delete(:heard)
        assert Enum.all?(heard, &(&1.source == nil or &1.source.player == ctx.uuid))
        for %{source: %{}} = one <- heard, do: one.event
      end
    end)
  end

  defp walk(ctx, {dx, dy, dz}, ground \\ 1) do
    p = TestConn.state(ctx.pid).player

    Client.send_raw(ctx.client, [
      Wire.frame(
        Data.id(:play, :serverbound, "move_player_pos"),
        <<p.x + dx::float-64, p.y + dy::float-64, p.z + dz::float-64, ground>>,
        ctx.client.threshold
      ),
      Wire.frame(Data.id(:play, :serverbound, "client_tick_end"), <<>>, ctx.client.threshold)
    ])

    TestWait.until(fn ->
      now = TestConn.state(ctx.pid).player
      abs(now.x - p.x - dx) + abs(now.y - p.y - dy) + abs(now.z - p.z - dz) < 1.0e-6
    end)
  end

  defp use_on(ctx, position) do
    Client.send_packet(ctx.client, :play, "use_item_on", [
      Wire.varint(0),
      Wire.position(position),
      <<1, 0.5::float-32, 1.0::float-32, 0.5::float-32, 0, 0>>,
      Wire.varint(1)
    ])
  end

  test "steps, landings, uses and meals are heard, a sneaking step is not", ctx do
    {x, y, z} = ctx.at
    listen(ctx)
    for _ <- 1..6, do: walk(ctx, {0.4, 0.0, 0.0})
    assert Enum.uniq(until(ctx, :step)) == [:step]

    walk(ctx, {0.0, 1.0, 0.0}, 0)
    walk(ctx, {0.0, -1.0, 0.0})
    assert :hit_ground in until(ctx, :hit_ground)

    use_on(ctx, {x + 1, y - 1, z + 2})
    assert :block_place in until(ctx, :block_place)
    use_on(ctx, {x + 1, y, z + 2})
    assert :container_open in until(ctx, :container_open)
    Client.send_packet(ctx.client, :play, "container_close", Wire.varint(1))
    assert :container_close in until(ctx, :container_close)

    Client.send_packet(ctx.client, :play, "set_carried_item", <<1::16>>)

    Client.send_packet(ctx.client, :play, "use_item", [
      Wire.varint(0),
      Wire.varint(2),
      <<0.0::float-32, 0.0::float-32>>
    ])

    until(ctx, :item_interact_start)
    TestPlayer.ticks(ctx.pid, 33)
    assert :eat in until(ctx, :eat)

    TestConn.replace(ctx.pid, &put_in(&1.player.input.shared_flags, 2))
    for _ <- 1..6, do: walk(ctx, {-0.1, 0.0, 0.0})
    walk(ctx, {0.0, 0.5, 0.0}, 0)
    walk(ctx, {0.0, -0.5, 0.0})
    refute :step in until(ctx, :hit_ground)
  end

  test "shears cut a tripwire unnoticed by its hooks, a hand does not (VMC-097a)", ctx do
    {x, y, z} = ctx.at
    hook = &Blocks.state("tripwire_hook", %{"facing" => &1, "attached" => "true"})
    wire = Blocks.state("tripwire", %{"attached" => "true", "east" => "true", "west" => "true"})
    {west, middle, east} = {{x - 1, y, z + 2}, {x, y, z + 2}, {x + 1, y, z + 2}}

    string = fn ->
      for {dx, state} <- [{-2, "stone"}, {2, "stone"}],
          do: TestBlocks.set({x + dx, y, z + 2}, Blocks.default_state(state))

      :ok = TestBlocks.set(west, hook.("east"))
      :ok = TestBlocks.set(east, hook.("west"))
      :ok = TestBlocks.set(middle, wire)
    end

    cut = fn ->
      Client.send_packet(ctx.client, :play, "player_action", [
        Wire.varint(ItemTypes.action_id("start_destroy_block")),
        Wire.position(middle),
        <<1>>,
        Wire.varint(1)
      ])

      TestPlayer.ticks(ctx.pid, 2)
      TestWait.until(fn -> TestBlocks.get(middle) == 0 end)
      Map.new(Blocks.properties(TestBlocks.get(west)))["powered"]
    end

    TestConn.replace(ctx.pid, fn state ->
      put_in(state.inventory.slots[36], ItemStack.new("shears"))
    end)

    string.()
    listen(ctx)
    assert cut.() == "false"
    assert :shear in until(ctx, :shear)

    TestConn.replace(ctx.pid, fn state ->
      put_in(state.inventory.slots[36], ItemStack.new("stick"))
    end)

    string.()
    assert cut.() == "true"
  end

  test "a shrieker that hears a player warns and then darkens it", ctx do
    {x, y, z} = ctx.at
    TestPlayer.tick_rate(100)
    :ok = TestBlocks.set({x + 3, y, z}, Blocks.state("sculk_shrieker", %{"can_summon" => "true"}))
    TestWait.until(fn -> within(ctx, &GameEvents.listening?/0) end)

    # The block entity is there; the peaceful world only shrieks.
    :ok = Valimc.World.Clock.configure({:difficulty, 1, true})
    source = fn -> Valimc.Player.Noise.source(TestConn.state(ctx.pid).player) end
    source = source.()

    within(ctx, fn ->
      GameEvents.emit(:sculk_sensor_tendrils_clicking, {x + 1.5, 64.0, z + 0.5}, source)
    end)

    warned =
      TestWait.until(fn ->
        warnings = TestConn.state(ctx.pid).player.warnings
        if warnings.level > 0, do: warnings
      end)

    assert %{level: 1, cooldown: 200} = warned
    darkness = EffectTypes.id("darkness")
    TestWait.until(fn -> TestPlayer.living(ctx.pid).effects[darkness] end)

    assert Blocks.state("sculk_shrieker", %{"can_summon" => "true"}) ==
             TestBlocks.get({x + 3, y, z})
  end

  test "a catalyst takes the experience of a player who dies near it", ctx do
    {x, y, z} = ctx.at
    :ok = TestBlocks.set({x + 2, y - 1, z}, Blocks.default_state("sculk_catalyst"))
    TestWait.until(fn -> within(ctx, &GameEvents.listening?/0) end)

    TestConn.replace(ctx.pid, fn state ->
      put_in(state.player.progression.experience.level, 5)
    end)

    Client.send_packet(ctx.client, :play, "chat_command", Wire.string("kill @s"))
    TestWait.until(fn -> TestConn.state(ctx.pid).life_stage != :alive end)

    TestWait.until(fn ->
      sculk =
        for dx <- -3..6, dz <- -4..4, do: TestBlocks.get({x + dx, y - 1, z + dz})

      Blocks.default_state("sculk") in sculk
    end)
  end
end
