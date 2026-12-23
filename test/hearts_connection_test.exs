defmodule Valimc.HeartsConnectionTest do
  @moduledoc """
  A creaking heart by night with a player near, over a connection (VMC-043m4):
  it wakes, brings its creaking, tells a comparator how near that is, lets
  resin out when the player strikes it, and takes it down when it breaks. What
  a heart does without a player is `Valimc.HeartsRegionTest`'s.
  """
  use ExUnit.Case, async: false
  @moduletag :tcp

  alias Valimc.Data.Blocks
  alias Valimc.Menus.Inventory
  alias Valimc.Player.{Abilities, Food, GameMode}
  alias Valimc.Protocol.{ItemStack, ItemTypes, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.{TestBlocks, TestPlayer, TestWait}

  @creaking "minecraft:creaking"

  setup do
    ctx = TestPlayer.scope("Heart", {158_000, 997}, survival: {2, false})
    Valimc.TestScope.isolate(Valimc.TestScope.neighborhood(ctx.key), item_simulation: true)
    TestPlayer.night()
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

    axe = %{
      ItemStack.new("netherite_axe")
      | components: %{"minecraft:enchantments" => %{"minecraft:efficiency" => 255}}
    }

    TestPlayer.save(ctx, player, %Inventory{slots: %{36 => axe}})
    {client, pid} = TestPlayer.login(ctx)
    {x, z} = {floor(ctx.pose.x), floor(ctx.pose.z)}
    Map.merge(ctx, %{client: client, pid: pid, heart: {x, 65, z + 3}})
  end

  defp section(ctx) do
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    Valimc.TestRegion.section(owner)
  end

  defp entries(ctx, type) do
    for {_, %{body: %{type: ^type}} = entry} <- section(ctx).entities.store.entries, do: entry
  end

  defp creaking(ctx), do: List.first(entries(ctx, @creaking))

  defp heart(ctx), do: section(ctx).hearts.blocks[ctx.heart]

  defp block(at), do: Map.new(Blocks.properties(TestBlocks.get(at)))

  defp resin(ctx) do
    {x, y, z} = ctx.heart

    for dx <- -1..1, dy <- -1..1, dz <- -1..1, at = {x + dx, y + dy, z + dz} do
      Blocks.name(Blocks.block_id(TestBlocks.get(at)))
    end
    |> Enum.count(&(&1 == "resin_clump"))
  end

  test "a heart wakes, brings its creaking, feels for it and dies with it", ctx do
    {x, y, z} = ctx.heart
    log = Blocks.state("pale_oak_log", %{"axis" => "y"})
    for at <- [{x, y - 1, z}, {x, y + 1, z}], do: :ok = TestBlocks.set(at, log)
    :ok = TestBlocks.set({x + 1, y - 1, z}, Blocks.default_state("stone"))

    dormant = %{"axis" => "y", "creaking_heart_state" => "dormant", "natural" => "true"}
    :ok = TestBlocks.set(ctx.heart, Blocks.state("creaking_heart", dormant))
    comparator = Blocks.state("comparator", %{"facing" => "west"})
    :ok = TestBlocks.set({x + 1, y, z}, comparator)

    %{entity: e, body: body} = TestWait.until(fn -> creaking(ctx) end)
    assert block(ctx.heart)["creaking_heart_state"] == "awake"
    assert body.data.home == ctx.heart
    assert abs(e.x - x - 0.5) <= 16 and abs(e.z - z - 0.5) <= 16
    TestWait.until(fn -> heart(ctx).creaking == e.uuid end)
    TestWait.until(fn -> heart(ctx).output > 0 end)
    TestWait.until(fn -> block({x + 1, y, z})["powered"] == "true" end)

    # The player strikes it: it sways unhurt, and resin comes out of the logs.
    client =
      Client.teleport(ctx.client, ctx.pid, %{x: e.x, y: e.y, z: e.z + 1.5, yaw: 180.0, pitch: 0.0})

    Client.send_packet(client, :play, "attack", Wire.varint(e.entity_id))
    TestWait.until(fn -> resin(ctx) > 0 end)
    assert %{body: %{alive: true}} = creaking(ctx)
    assert heart(ctx).creaking == e.uuid

    # Its heart breaks: it comes down and is gone, and the heart pays.
    client = Client.teleport(client, ctx.pid, Map.take(ctx.pose, [:x, :y, :z, :yaw, :pitch]))

    # It stands again, as digging at full speed needs.
    pose = <<ctx.pose.x::float-64, ctx.pose.y::float-64, ctx.pose.z::float-64, 1>>
    Client.send_packet(client, :play, "move_player_pos", pose)

    TestWait.until(fn ->
      TestPlayer.tick(ctx.pid, true)
      TestPlayer.state(ctx.pid).player.motion.on_ground
    end)

    Client.send_packet(client, :play, "player_action", [
      Wire.varint(ItemTypes.action_id("start_destroy_block")),
      Wire.position(ctx.heart),
      <<1, 7>>
    ])

    TestWait.until(fn ->
      TestPlayer.tick(ctx.pid)
      match?(%{body: %{data: %{tearing_down: true}}}, creaking(ctx))
    end)

    assert Enum.any?(section(ctx).entities.store.entries, &match?({_, %{kind: :orb}}, &1))
    TestWait.until(fn -> creaking(ctx) == nil end)
  end
end
