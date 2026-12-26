defmodule Valimc.SpectatingConnectionTest do
  @moduledoc """
  A spectator among players (VMC-016b2): it looks through one it clicks, which
  another spectator sees it vanish for, and goes to one its menu names; it looks
  into chests, not into one whose loot was never rolled, and is told that a
  portal leads nowhere; and it generates nothing while the rule forbids it. What
  every block opens, whose eyes a click takes and who sees whom is the stage
  `spectators`'.
  """
  use ExUnit.Case, async: false
  @moduletag :tcp
  @moduletag timeout: 180_000

  alias Valimc.Data.{Blocks, Grid}
  alias Valimc.Menus.Inventory
  alias Valimc.Player.{Abilities, Food, GameMode}
  alias Valimc.Protocol.{Data, ItemStack, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.{TestBlocks, TestConn, TestPlayer, TestRegion, TestScope, TestWait, TestWorld}
  alias Valimc.World.GameRules
  alias Valimc.World.Section.BlockData

  @area {176_000, 1_231}

  setup do
    ctx = TestPlayer.scope("Hero", @area)
    # After the players have left, before the world's files go.
    on_exit(&TestScope.stop_dimensions/0)
    TestScope.isolate(TestScope.neighborhood(ctx.key), item_simulation: true)
    {hero, pid} = enter(ctx, :creative, 4.0)
    {spectator, eyes} = enter(another(ctx, "Ghost"), :spectator, 0.0)
    Map.merge(ctx, %{hero: hero, hero_pid: pid, client: spectator, pid: eyes})
  end

  # One more player in the same world.
  defp another(ctx, name) do
    other = TestPlayer.scope(name, @area)
    Application.put_env(:valimc, :world_path, ctx.base)

    %{
      other
      | base: ctx.base,
        key: ctx.key,
        pose: ctx.pose,
        path: Valimc.Player.Storage.path(ctx.base, other.uuid)
    }
  end

  defp enter(ctx, mode, east) do
    player =
      Map.merge(ctx.pose, %{
        x: ctx.pose.x + east,
        game_mode: GameMode.new(mode),
        abilities: Abilities.for_mode(mode),
        motion: %Valimc.Player.Motion{on_ground: mode != :spectator},
        living: %Valimc.Living{health: %Valimc.Living.Health{value: 20.0}},
        last_death: nil,
        food: %Food{}
      })

    TestPlayer.save(ctx, player, Inventory.new())
    TestPlayer.login(ctx)
  end

  defp player(pid), do: TestPlayer.state(pid).player

  # The client past the first packet `find` recognizes, and what it found.
  defp until(client, find, deadline \\ System.monotonic_time(:second) + 20) do
    assert System.monotonic_time(:second) < deadline
    {id, body, client} = Client.read(client)
    packet = Data.name(:play, :clientbound, id)
    client = Client.auto_reply(client, :play, packet, body)
    if find.(packet, body), do: client, else: until(client, find, deadline)
  end

  defp camera(id), do: &(&1 == "set_camera" and &2 == IO.iodata_to_binary(Wire.varint(id)))
  defp says(key), do: &(&1 == "system_chat" and :binary.match(&2, key) != :nomatch)

  defp entity(packet, id) do
    fn name, body ->
      body = if name == "remove_entities", do: elem(Wire.take_varint(body), 1), else: body
      name == packet and match?({^id, _}, Wire.take_varint(body))
    end
  end

  defp use_on(client, at, sequence) do
    Client.send_packet(client, :play, "use_item_on", [
      Wire.varint(0),
      Wire.position(at),
      Wire.varint(2),
      <<0.5::float-32, 0.5::float-32, 0.0::float-32, 0, 0>>,
      Wire.varint(sequence)
    ])
  end

  # The sections of the chunks sent to `client` before it is answered a ping.
  defp sections(client, seen \\ MapSet.new()) do
    {id, body, client} = Client.read(client)
    packet = Data.name(:play, :clientbound, id)
    client = Client.auto_reply(client, :play, packet, body)

    case packet do
      "pong_response" ->
        {seen, client}

      "level_chunk_with_light" ->
        <<x::signed-32, z::signed-32, _::binary>> = body
        sections(client, MapSet.put(seen, Grid.region_key({x, z})))

      _ ->
        sections(client, seen)
    end
  end

  defp chunk_in(section) do
    fn
      "level_chunk_with_light", <<x::signed-32, z::signed-32, _::binary>> ->
        Grid.region_key({x, z}) == section

      _, _ ->
        false
    end
  end

  defp ping(client), do: Client.send_packet(client, :play, "ping_request", <<1::64>>)

  test "it looks through who it clicks, unseen, and goes to who its menu names", ctx do
    {hero, me} = {player(ctx.hero_pid).entity_id, player(ctx.pid).entity_id}
    {watcher, _} = enter(another(ctx, "Watcher"), :spectator, 1.0)
    watcher = until(watcher, entity("add_entity", me))
    client = until(ctx.client, entity("add_entity", hero))

    # Its own mode decides: the hero's click does nothing.
    Client.send_packet(ctx.hero, :play, "spectator_action", Wire.varint(me + 1))
    Client.send_packet(client, :play, "spectator_action", Wire.varint(hero + 1))
    client = until(client, camera(hero))
    until(watcher, entity("remove_entities", me))
    refute is_map_key(player(ctx.hero_pid), :camera)
    TestPlayer.tick(ctx.pid)
    assert player(ctx.pid).x == ctx.pose.x + 4.0

    # Who it looks through changes dimension, and it comes along (VMC-060a).
    there = %{ctx.pose | y: 70.0} |> Map.put(:dimension, :the_nether)
    deadline = System.monotonic_time(:millisecond) + 5_000
    {:ok, :ok} = GenServer.call(ctx.hero_pid, {:command_op, {:teleport, there}, deadline}, 6_000)

    TestWait.until(fn ->
      TestPlayer.tick(ctx.pid)
      match?(%{dimension: :the_nether, y: 70.0}, player(ctx.pid))
    end)

    refute is_map_key(player(ctx.pid), :camera)
    client = until(client, fn name, _ -> name == "respawn" end)
    back = Map.put(ctx.pose, :dimension, :overworld)

    for pid <- [ctx.hero_pid, ctx.pid] do
      deadline = System.monotonic_time(:millisecond) + 5_000
      {:ok, :ok} = GenServer.call(pid, {:command_op, {:teleport, back}, deadline}, 6_000)
    end

    client = until(client, fn name, _ -> name == "respawn" end)
    watcher = until(watcher, entity("add_entity", me))
    client = until(client, entity("add_entity", hero))
    Client.send_packet(client, :play, "spectator_action", Wire.varint(hero + 1))
    client = until(client, camera(hero))
    until(watcher, entity("remove_entities", me))

    # The menu's teleport gives it its own eyes back, beside who it names.
    :ok = TestConn.teleport(ctx.hero_pid, %{ctx.pose | x: ctx.pose.x + 30.0, yaw: 90.0})
    Client.send_packet(ctx.hero, :play, "teleport_to_entity", player(ctx.pid).uuid)
    Client.send_packet(client, :play, "teleport_to_entity", ctx.uuid)
    client = until(client, camera(me))
    until(watcher, entity("add_entity", me))
    assert %{x: x, yaw: 90.0} = player = player(ctx.pid)
    assert x == ctx.pose.x + 30.0 and not is_map_key(player, :camera)
    assert player(ctx.hero_pid).x == x

    # An operator's mode keys make it one too.
    Client.send_packet(ctx.hero, :play, "change_game_mode", Wire.varint(3))
    TestWait.until(fn -> player(ctx.hero_pid).game_mode.current == :spectator end)

    # The menu reaches into other dimensions.
    there = %{ctx.pose | y: 70.0} |> Map.put(:dimension, :the_nether)
    deadline = System.monotonic_time(:millisecond) + 5_000
    {:ok, :ok} = GenServer.call(ctx.hero_pid, {:command_op, {:teleport, there}, deadline}, 6_000)
    TestWait.until(fn -> player(ctx.hero_pid).dimension == :the_nether end)
    Client.send_packet(client, :play, "teleport_to_entity", ctx.uuid)
    until(client, fn name, _ -> name == "respawn" end)
    assert %{dimension: :the_nether, y: 70.0, x: x} = player(ctx.pid)
    assert x == player(ctx.hero_pid).x
  end

  test "it looks into chests, not at loot never rolled, and through no portal", ctx do
    {x, z} = {floor(ctx.pose.x), floor(ctx.pose.z)}
    [chest, sealed, box, portal] = for dx <- -1..2, do: {x + dx, 64, z + 2}
    :ok = TestBlocks.set(chest, Blocks.default_state("chest"))
    :ok = TestBlocks.set(sealed, Blocks.default_state("chest"))
    :ok = TestBlocks.set(box, Blocks.default_state("shulker_box"))
    :ok = TestBlocks.set(put_elem(box, 1, 65), Blocks.default_state("stone"))
    :ok = TestBlocks.set(portal, Blocks.default_state("nether_portal"))
    {:ok, owner} = TestWorld.owner(ctx.key)
    table = {:compound, %{"LootTable" => {:string, "minecraft:chests/simple_dungeon"}}}

    TestRegion.replace_section(owner, fn section ->
      {:ok, section} = BlockData.replace(section, sealed, table)
      section
    end)

    client = until(use_on(ctx.client, chest, 1), fn name, _ -> name == "open_screen" end)
    TestWait.until(fn -> TestPlayer.state(ctx.pid).table_menu != nil end)

    # It moves nothing there, and nobody sees the lid open.
    refute TestPlayer.state(ctx.pid).table_menu.opener
    Client.send_packet(client, :play, "container_close", Wire.varint(1))
    TestWait.until(fn -> TestPlayer.state(ctx.pid).table_menu == nil end)

    client = until(use_on(client, sealed, 2), says("container.spectatorCantOpen"))
    client = until(use_on(client, box, 3), fn name, _ -> name == "open_screen" end)
    Client.send_packet(client, :play, "container_close", Wire.varint(2))
    TestWait.until(fn -> TestPlayer.state(ctx.pid).table_menu == nil end)
    until(use_on(client, portal, 4), says("spectator.cannot_teleport"))

    # The loot waits for who may open it.
    use_on(ctx.hero, sealed, 1)
    menu = TestWait.until(fn -> TestPlayer.state(ctx.hero_pid).table_menu end)
    assert Enum.any?(Tuple.to_list(menu.view.slots), &match?(%ItemStack{}, &1))
  end

  test "it generates nothing while the rule forbids it", ctx do
    rule = :spectators_generate_chunks
    on_exit(fn -> GameRules.set(rule, true) end)
    :ok = GameRules.set(rule, false)
    # Ten sections on, where the view reaches into others.
    away = %{ctx.pose | x: ctx.pose.x + 1_280.0}
    :ok = TestConn.teleport(ctx.pid, away)
    client = until(ctx.client, fn name, _ -> name == "forget_level_chunk" end)
    Process.sleep(1_000)
    {seen, client} = client |> ping() |> sections()

    # Only the section it is in, which its session loads, has chunks to show.
    own = Grid.region_key(Grid.chunk_key(away.x, away.z))
    assert MapSet.subset?(seen, MapSet.new([own, ctx.key]))
    {rx, rz} = own
    assert TestWorld.lookup({rx - 1, rz}) == nil

    # Where others keep chunks loaded it sees them.
    Client.send_packet(client, :play, "teleport_to_entity", ctx.uuid)
    client = until(client, chunk_in(ctx.key))

    # And everywhere once the rule allows it again, without another step.
    :ok = TestConn.teleport(ctx.pid, away)
    client = until(client, fn name, _ -> name == "forget_level_chunk" end)
    :ok = GameRules.set(rule, true)
    TestWait.until(fn -> TestWorld.lookup({rx - 1, rz}) end)
    until(client, chunk_in({rx - 1, rz}))
  end
end
