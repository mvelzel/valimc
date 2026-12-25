defmodule Valimc.BystanderConnectionTest do
  @moduledoc """
  What a player's acts look and sound like, to itself and to another beside it
  (VMC-097l), over two connections. Each differed from Mojang's own server when
  the same acts were played against both.
  """
  use ExUnit.Case, async: false
  @moduletag :tcp

  alias Valimc.Data.Blocks
  alias Valimc.Menus.Inventory
  alias Valimc.Player.{Abilities, GameMode, PlayerList}
  alias Valimc.Protocol.{Data, ItemStack, ItemTypes, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.{TestBlocks, TestConn, TestWait}

  setup do
    [actor, watcher] =
      for name <- ["Does", "Sees"] do
        name = name <> Integer.to_string(System.unique_integer([:positive]))
        {_, client} = Client.login(name)
        on_exit(fn -> Client.close(client) end)
        client = Client.load_world(client)
        Client.send_packet(client, :play, "player_loaded", <<>>)
        pid = Enum.find(PlayerList.all(), &(&1.name == name)).pid
        %{client: Client.barrier(client), pid: pid}
      end

    # Beside each other, on the ground the actor stands on.
    %{x: x, y: y, z: z, entity_id: id} = TestConn.state(actor.pid).player
    pose = %{x: x + 2.0, y: y, z: z, yaw: 0.0, pitch: 0.0}
    watcher = %{watcher | client: Client.teleport(watcher.client, watcher.pid, pose)}
    at = {floor(x), floor(y), floor(z) + 1}

    TestWait.until(fn ->
      Map.has_key?(link(watcher.pid).entity_replication.tracked, id)
    end)

    {:ok, actor: actor, watcher: watcher, at: at, id: id}
  end

  # The connection's own half of the player.
  defp link(pid), do: :sys.get_state(pid)

  defp play(player, mode, stack) do
    TestConn.replace(player.pid, fn state ->
      inventory = %{
        Inventory.new(mode == :creative)
        | slots: if(stack, do: %{36 => stack}, else: %{})
      }

      player = %{
        state.player
        | game_mode: GameMode.new(mode),
          abilities: Abilities.for_mode(mode)
      }

      %{state | player: player, inventory: inventory}
    end)
  end

  defp put(position, block) do
    on_exit(fn -> TestBlocks.set(position, 0) end)
    TestBlocks.set(position, Blocks.state(elem(block, 0), elem(block, 1)))
  end

  defp use_on(player, position) do
    Client.send_packet(player.client, :play, "use_item_on", [
      Wire.varint(0),
      Wire.position(position),
      <<1, 0.5::float-32, 0.25::float-32, 0.5::float-32, 0, 0>>,
      Wire.varint(1)
    ])
  end

  defp act(player, action, position, sequence \\ 1) do
    Client.send_packet(player.client, :play, "player_action", [
      Wire.varint(ItemTypes.action_id(action)),
      Wire.position(position),
      <<1>>,
      Wire.varint(sequence)
    ])
  end

  # Every packet since the last look, in order, as `{name, body}`.
  defp seen(player) do
    client = Client.send_packet(player.client, :play, "ping_request", <<9::64>>)
    seen(client, [])
  end

  defp seen(client, acc) do
    {id, body, client} = Client.read(client)

    case Data.name(:play, :clientbound, id) do
      "pong_response" when body == <<9::64>> -> Enum.reverse(acc)
      name -> seen(Client.auto_reply(client, :play, name, body), [{name, body} | acc])
    end
  end

  defp looked(player), do: %{player | client: Client.sync(player.client)}

  # A level event as `{type, data}`.
  defp events(packets),
    do: for({"level_event", <<t::32, _::64, d::signed-32, _>>} <- packets, do: {t, d})

  defp named(packets, name), do: for({^name, body} <- packets, do: body)

  test "digging throws dust for both and breaks for the other; the change goes ahead of its acknowledgement",
       %{actor: actor, watcher: watcher, at: at} do
    put(at, {"dirt", %{}})
    play(actor, :survival, ItemStack.new("wooden_shovel"))
    # In the air it would dig at a fifth of the speed.
    Client.send_packet(actor.client, :play, "move_player_status_only", <<1>>)
    TestWait.until(fn -> TestConn.state(actor.pid).player.motion.on_ground end)
    {actor, watcher} = {looked(actor), looked(watcher)}
    dirt = Blocks.default_state("dirt")

    act(actor, "start_destroy_block", at, 1)

    TestWait.until(fn ->
      with %{attempt: %{observed: now, started: from}} <- TestConn.state(actor.pid).mining,
           do: now > from + 6,
           else: (_ -> false)
    end)

    act(actor, "stop_destroy_block", at, 2)
    TestWait.until(fn -> TestBlocks.get(at) == 0 end)

    own = seen(actor)
    others = seen(watcher)
    assert Enum.any?(events(own), &match?({t, 1} when t in [2019, 2020], &1))
    assert Enum.any?(events(others), &match?({t, 1} when t in [2019, 2020], &1))
    # The digger's client played its own break.
    refute {2001, dirt} in events(own)
    assert {2001, dirt} in events(others)

    names = Enum.map(own, &elem(&1, 0))
    change = Enum.find_index(names, &(&1 in ["block_update", "section_blocks_update"]))
    ack = Enum.find_index(own, &(&1 == {"block_changed_ack", <<2>>}))
    assert change < ack
  end

  test "the answer to a break at the edge of a 16-block cube waits a tick", ctx do
    play(ctx.actor, :creative, nil)
    actor = looked(ctx.actor)
    {x, y, z} = ctx.at
    middle = &(&1 - Integer.mod(&1, 16) + 8)
    # Far out of reach: only acknowledged.
    {x, y, z} = {middle.(x) + 64, middle.(y), middle.(z)}

    {held, _} =
      Enum.map_reduce([{x, y, z}, {x, y, z - 8}, {x, y - 8, z}], actor.client, fn at, client ->
        from = System.monotonic_time(:millisecond)
        act(actor, "stop_destroy_block", at, 3)
        {_, client} = Client.await(client, :play, "block_changed_ack")
        {System.monotonic_time(:millisecond) - from, client}
      end)

    assert [_, side, below] = held
    assert side >= 49 and below >= 49
  end

  test "a tool that wears out breaks for both while they still see it", ctx do
    put(ctx.at, {"dirt", %{}})
    worn = put_in(ItemStack.new("wooden_shovel").components["minecraft:damage"], 58)
    play(ctx.actor, :survival, worn)
    {actor, watcher} = {looked(ctx.actor), looked(ctx.watcher)}
    act(actor, "start_destroy_block", ctx.at, 1)
    TestWait.until(fn -> TestConn.state(actor.pid).mining != nil end)
    act(actor, "stop_destroy_block", ctx.at, 2)
    TestWait.until(fn -> TestConn.state(actor.pid).inventory.slots == %{} end)
    # Both hear the entity event before the slot is empty.
    own = seen(actor)
    broke = {"entity_event", <<ctx.id::32, 47>>}

    assert Enum.find_index(own, &(&1 == broke)) <
             Enum.find_index(own, &(elem(&1, 0) == "container_set_content"))

    assert broke in seen(watcher)
  end

  test "a helmet that wears out breaks for both while the other still sees it", ctx do
    helmet = ItemStack.new("diamond_helmet")
    play(ctx.actor, :survival, nil)

    TestConn.replace(ctx.actor.pid, fn state ->
      worn = put_in(helmet.components["minecraft:damage"], 362)

      %{state | inventory: %{state.inventory | slots: %{5 => worn}}}
      |> Valimc.Player.ItemUse.publish_equipment()
    end)

    # The other sees it worn first.
    TestWait.until(fn ->
      Enum.any?(seen(ctx.watcher), &(elem(&1, 0) == "set_equipment"))
    end)

    {actor, watcher} = {looked(ctx.actor), looked(ctx.watcher)}
    who = TestConn.state(actor.pid).player.name
    Valimc.Net.Console.execute("damage #{who} 4 minecraft:mob_attack")
    TestWait.until(fn -> TestConn.state(actor.pid).inventory.slots == %{} end)
    broke = {"entity_event", <<ctx.id::32, 49>>}
    assert broke in seen(actor)

    others = seen(watcher)
    names = Enum.map(others, &elem(&1, 0))
    taken = Enum.find_index(names, &(&1 == "set_equipment"))
    assert Enum.find_index(others, &(&1 == broke)) < (taken || length(others))
  end

  test "placing and throwing are heard and seen, once and only by the other", ctx do
    {x, y, z} = ctx.at
    put({x, y - 1, z}, {"dirt", %{}})
    put(ctx.at, {"air", %{}})
    play(ctx.actor, :survival, ItemStack.new("stone", 2))
    {actor, watcher} = {looked(ctx.actor), looked(ctx.watcher)}
    use_on(actor, {x, y - 1, z})
    TestWait.until(fn -> TestBlocks.get(ctx.at) == Blocks.default_state("stone") end)
    own = seen(actor)
    others = seen(watcher)
    assert named(own, "sound") == [] and named(own, "swing_animation") == []
    assert [_] = named(others, "sound")
    assert [_] = named(others, "swing_animation")

    act(actor, "drop_item", {0, 0, 0}, 0)
    TestWait.until(fn -> TestConn.state(actor.pid).inventory.slots == %{} end)
    assert [_] = named(seen(watcher), "swing_animation")
  end

  test "a creative player's break of a bed's foot takes the whole bed and drops nothing", ctx do
    {x, y, z} = ctx.at
    put(ctx.at, {"red_bed", %{"part" => "foot", "facing" => "south"}})
    put({x, y, z + 1}, {"red_bed", %{"part" => "head", "facing" => "south"}})
    play(ctx.actor, :creative, nil)
    {actor, watcher} = {looked(ctx.actor), looked(ctx.watcher)}
    act(actor, "start_destroy_block", ctx.at)
    TestWait.until(fn -> TestBlocks.get(ctx.at) == 0 and TestBlocks.get({x, y, z + 1}) == 0 end)
    Process.sleep(150)
    others = seen(watcher)
    assert named(others, "add_entity") == []
    head = Blocks.state("red_bed", %{"part" => "head", "facing" => "south"})
    assert {2001, head} in events(others)
  end

  test "a hurt player is heard by the other, its own client by the damage event", ctx do
    play(ctx.actor, :survival, nil)
    {actor, watcher} = {looked(ctx.actor), looked(ctx.watcher)}
    TestConn.fall_damage(actor.pid, 4.0)
    own = seen(actor)
    assert named(own, "damage_event") != [] and named(own, "sound") == []
    others = seen(watcher)
    assert named(others, "damage_event") != [] and named(others, "sound") != []
  end

  test "fire lights candles and campfires", ctx do
    flint = ItemStack.new("flint_and_steel")

    for name <- ["candle", "campfire"] do
      put(ctx.at, {name, %{"lit" => "false"}})
      play(ctx.actor, :survival, flint)
      use_on(looked(ctx.actor), ctx.at)
      TestWait.until(fn -> Valimc.Blocks.Lightable.lit?(TestBlocks.get(ctx.at)) end)
    end
  end

  test "an instant health effect heals", ctx do
    play(ctx.actor, :survival, nil)

    TestConn.replace(ctx.actor.pid, fn state ->
      {:ok, health} = Valimc.Living.Health.set(state.player.living.health, 5.0)
      put_in(state.player.living.health, health)
    end)

    {:ok, effect} = Valimc.Living.Effects.new(1, 1)
    TestConn.add_effect(ctx.actor.pid, Valimc.Data.EffectTypes.id("instant_health"), effect)
    TestWait.until(fn -> TestConn.state(ctx.actor.pid).player.living.health.value == 13.0 end)
  end
end
