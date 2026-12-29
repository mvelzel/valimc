defmodule Valimc.ServerSettingsTest do
  # What `server.properties` changes of a running server (VMC-010h); how it reads is
  # checked against vanilla (stage `server_settings`).
  use ExUnit.Case, async: false
  @moduletag :tcp
  alias Valimc.Admin.{Lists, Properties, Protection}
  alias Valimc.Net.{Query, Status}
  alias Valimc.Player.GameMode
  alias Valimc.Protocol.{Data, ItemTypes, Wire}
  alias Valimc.Session.Replication
  alias Valimc.{TestPlayer, TestWait}
  alias Valimc.World.{Clock, Settings, TickRate}
  alias Valimc.TestClient, as: Client

  setup do
    before = Application.get_all_env(:valimc)

    on_exit(fn ->
      Application.put_all_env(valimc: before)
      Status.changed()
    end)

    Status.changed()
  end

  defp intend(client, host \\ "h", intent \\ 1) do
    version = Wire.varint(Valimc.protocol_version())
    Client.send_raw(client, Wire.frame(0, [version, Wire.string(host), <<1::16, intent>>]))
  end

  defp status(client, host \\ "h") do
    intend(client, host)

    Client.send_raw(client, Wire.frame(0, <<>>))
    {0, body, _} = Client.read(client)
    {json, <<>>} = Wire.take_string(body)
    :json.decode(json)
  end

  defp name(prefix), do: prefix <> Integer.to_string(System.unique_integer([:positive]))

  test "a file gives the settings, a variable goes before it, and the rest stays" do
    path = Path.join(System.tmp_dir!(), name("server") <> ".properties")
    File.write!(path, "motd=From the file\\n§6two\nmax-players=7\nview-distance=many\n")
    on_exit(fn -> File.rm(path) end)
    distance = Valimc.config(:view_distance)
    environment = %{"VALIMC_PROPERTIES" => path, "VALIMC_MAX_PLAYERS" => "9"}

    log = ExUnit.CaptureLog.capture_log(fn -> Properties.load!(environment) end)
    assert log =~ "view-distance"
    assert Valimc.config(:motd) == "From the file\n§6two"
    assert Valimc.config(:max_players) == 9
    assert Valimc.config(:view_distance) == distance
    assert Valimc.config(:generator) == :vanilla

    assert_raise RuntimeError, ~r/VALIMC_QUERY/, fn ->
      Properties.load!(%{"VALIMC_QUERY" => "yes"})
    end
  end

  test "the server list names who allows it, or nobody" do
    player = name("Listed")
    {uuid, client} = Client.login(player)
    on_exit(fn -> Client.close(client) end)
    _client = Client.load_world(client)

    %{"players" => players, "description" => motd} = status(Client.connect())
    assert motd == Valimc.config(:motd)
    assert players["online"] >= 1
    named = %{"id" => Valimc.Data.UUID.to_string(uuid), "name" => player}
    unnamed = %{"id" => Valimc.Data.UUID.to_string(<<0::128>>), "name" => "Anonymous Player"}
    assert Enum.any?(players["sample"], &(&1 in [named, unnamed]))

    Application.put_env(:valimc, :hide_online_players, true)
    Status.changed()
    assert status(Client.connect())["players"]["sample"] == []
  end

  test "an old server list is answered, and none without enable-status" do
    client = Client.connect()
    Client.send_raw(client, <<254, 1>>)
    {:ok, <<255, _::16, text::binary>>} = :gen_tcp.recv(client.socket, 0, 5000)
    assert :unicode.characters_to_binary(text, {:utf16, :big}) =~ "§1\0127\0#{Valimc.version()}\0"

    Application.put_env(:valimc, :enable_legacy_status, false)
    client = Client.connect()
    Client.send_raw(client, <<254, 1>>)
    assert {:error, _} = :gen_tcp.recv(client.socket, 0, 500)

    Application.put_env(:valimc, :enable_status, false)
    client = Client.connect()
    intend(client)
    assert {:error, :closed} = :gen_tcp.recv(client.socket, 0, 5000)
  end

  test "only an address with an allowed id is answered, and the contact is shown" do
    Application.put_env(:valimc, :allowed_connection_ids, "one, two")
    Application.put_env(:valimc, :status_contact, "https://example.org/abuse")
    Status.changed()
    long = "h?_id=two&note=" <> String.duplicate("é", 1000)
    assert status(Client.connect(), long)["contact"] == "https://example.org/abuse"

    for host <- ["h", "h?_id=three"], intent <- [1, 2] do
      client = Client.connect()
      intend(client, host, intent)
      assert {:error, :closed} = :gen_tcp.recv(client.socket, 0, 5000)
    end

    # An old list says no address at all.
    client = Client.connect()
    Client.send_raw(client, <<254, 1>>)
    assert {:error, :closed} = :gen_tcp.recv(client.socket, 0, 5000)
  end

  test "a query needs its challenge" do
    start_supervised!({Query, port: 0})
    {:ok, socket} = :gen_udp.open(0, [:binary, active: false, ip: {127, 0, 0, 1}])

    ask = fn packet ->
      :ok = :gen_udp.send(socket, {127, 0, 0, 1}, Query.port(), packet)
      with {:ok, {_, _, reply}} <- :gen_udp.recv(socket, 0, 1000), do: reply
    end

    <<9, 1::32, challenge::binary>> = ask.(<<0xFE, 0xFD, 9, 1::32>>)
    challenge = challenge |> String.trim_trailing(<<0>>) |> String.to_integer()
    assert <<0, 1::32, rest::binary>> = ask.(<<0xFE, 0xFD, 0, 1::32, challenge::32>>)
    assert String.starts_with?(rest, Valimc.config(:motd) <> "\0SMP\0")
    assert {:error, :timeout} = ask.(<<0xFE, 0xFD, 0, 1::32, challenge + 1::32>>)
  end

  test "a client over the rate limit is disconnected" do
    {_, client} = Client.login(name("Fast"))
    on_exit(fn -> Client.close(client) end)
    Application.put_env(:valimc, :rate_limit, 5)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        Valimc.TestWait.until(fn ->
          pinged(client) != :ok or drained?(client.socket)
        end)
      end)

    assert log =~ "exceeded rate-limit"
  end

  defp pinged(client) do
    ping = Wire.frame(Data.id(:play, :serverbound, "ping_request"), <<7::64>>, client.threshold)
    :gen_tcp.send(client.socket, List.duplicate(ping, 20))
  end

  # Whether the server closed the socket, with what it had sent read away.
  defp drained?(socket) do
    case :gen_tcp.recv(socket, 0, 100) do
      {:ok, _} -> drained?(socket)
      {:error, reason} -> reason == :closed
    end
  end

  # What the settings say of the world and its players (VMC-010h2).

  defp put(values), do: Application.put_all_env(valimc: values)

  defp flyer(prefix, x) do
    ctx = TestPlayer.scope(prefix, {x, 3500})
    mode = GameMode.new(:survival)

    player =
      Map.merge(ctx.pose, %{
        living: %Valimc.Living{},
        game_mode: mode,
        abilities: GameMode.abilities(mode, false),
        motion: %Valimc.Player.Motion{},
        last_death: nil,
        food: %Valimc.Player.Food{}
      })

    TestPlayer.save(ctx, player, %Valimc.Menus.Inventory{})
    {client, pid} = TestPlayer.login(ctx)
    {ctx, client, pid}
  end

  defp move(client, {x, y, z}) do
    body = <<x::float-64, y::float-64, z::float-64, 0>>
    Client.send_packet(client, :play, "move_player_pos", body)
    Client.send_packet(client, :play, "client_tick_end", <<>>)
  end

  test "a player that hangs in the air is disconnected after 80 ticks, unless flight is allowed" do
    {%{pose: pose}, client, pid} = flyer("Floats", 160_000)
    client = Client.teleport(client, pid, %{pose | y: 90.0})
    floating = fn -> elem(TestPlayer.state(pid).floating, 0) end

    # Falling is no floating.
    move(client, {pose.x, 89.9, pose.z})
    TestWait.until(fn -> TestPlayer.state(pid).player.y == 89.9 end)
    assert floating.() == nil

    move(client, {pose.x + 0.1, 89.9, pose.z})
    TestWait.until(fn -> floating.() == 0 end)
    TestPlayer.ticks(pid, 80)
    assert floating.() == 80

    Application.put_env(:valimc, :allow_flight, true)
    move(client, {pose.x + 0.2, 89.9, pose.z})
    TestWait.until(fn -> floating.() == nil end)

    Application.put_env(:valimc, :allow_flight, false)
    move(client, {pose.x + 0.3, 89.9, pose.z})
    TestWait.until(fn -> floating.() == 0 end)
    TestPlayer.ticks(pid, 80)
    ref = Process.monitor(pid)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        clock = TestPlayer.state(pid).simulation_clock
        due = %{clock | deadline: System.monotonic_time(:millisecond)}
        Valimc.TestConn.replace(pid, &%{&1 | simulation_clock: due})
        send(pid, {:player_tick, clock.token})
        assert_receive {:DOWN, ^ref, :process, _, _}, 30_000
      end)

    assert log =~ "was kicked for floating too long!"
  end

  test "who is no operator changes nothing near the spawn" do
    {%{pose: pose} = ctx, client, pid} = flyer("Guest", 170_000)
    spawn = Valimc.World.Settings.get(:spawn)
    on_exit(fn -> Valimc.World.Settings.put(spawn: spawn) end)
    {x, z} = {floor(pose.x), floor(pose.z)}
    :ok = Valimc.World.Settings.put(spawn: %{spawn | position: {x - 14, 64, z}})
    put(operators: [], spawn_protection: 16)
    {near, far} = {{x + 2, 64, z}, {x + 3, 64, z}}

    # Without an operator nothing is protected.
    refute Protection.protected?(ctx.uuid, near)
    operator = %{uuid: :crypto.strong_rand_bytes(16), name: name("Operator")}
    me = %{uuid: ctx.uuid, name: ctx.name}
    [_] = Lists.add_ops([operator], 4)
    on_exit(fn -> Lists.remove_ops([operator, me]) end)
    assert Protection.protected?(ctx.uuid, near)
    refute Protection.protected?(ctx.uuid, far)
    refute Protection.protected?(operator.uuid, near)

    plant = Valimc.Data.Blocks.default_state("short_grass")
    :ok = Valimc.TestBlocks.set(near, plant)
    :ok = Valimc.TestBlocks.set(far, plant)

    dig = fn position ->
      Client.send_packet(client, :play, "player_action", [
        Wire.varint(ItemTypes.action_id("start_destroy_block")),
        Wire.position(position),
        <<1, 1>>
      ])
    end

    dig.(near)
    {body, _} = Client.await(client, :play, "system_chat")
    assert body =~ "build.spawn_protection" and body =~ "#{x + 2}, 64, #{z}"
    dig.(far)
    TestWait.until(fn -> Valimc.TestBlocks.get(far) == 0 end)
    assert Valimc.TestBlocks.get(near) == plant

    [_] = Lists.add_ops([me], 4)
    dig.(near)

    TestWait.until(fn ->
      TestPlayer.tick(pid)
      Valimc.TestBlocks.get(near) == 0
    end)
  end

  test "a server without players pauses, and goes on for the first" do
    TestWait.until(fn -> Valimc.Player.PlayerList.count() == 0 end)
    put(pause_when_empty_seconds: 1)
    TestWait.until(fn -> TickRate.published().paused end)
    assert {false, _} = TickRate.run?({0, 0})

    {_, client} = Client.login(name("First"))
    on_exit(fn -> Client.close(client) end)
    refute TickRate.published().paused
    assert {true, _} = TickRate.run?({0, 0})
  end

  @tag :tmp_dir
  test "a game mode and a difficulty that are given go before the world's", %{tmp_dir: dir} do
    :ok = Settings.write(dir, %{default_game_mode: :adventure, white_list: true})
    put(default_game_mode: :spectator, given_settings: [:default_game_mode])
    {:ok, owner} = Settings.start_link(dir: dir, name: nil)
    assert :sys.get_state(owner).saved == %{white_list: true}

    put(difficulty: :hard, max_world_size: 1000)
    {:ok, clock} = Clock.start_link(name: nil, world_path: dir, tick_interval_ms: 60_000)
    assert Clock.snapshot(clock).difficulty.level == 3
    [{_, border, _}] = :ets.lookup(:sys.get_state(clock).table, {:border, "minecraft:overworld"})
    assert Valimc.World.Border.bounds(border) == {-1000.0, -1000.0, 1000.0, 1000.0}
  end

  test "updates past the longest chain are dropped" do
    dirt = Valimc.Data.Blocks.default_state("dirt")
    {:ok, blocks} = Valimc.World.Blocks.new({0, 0})
    :ok = Valimc.World.Blocks.put(blocks, %{{8, 64, 8} => dirt})
    run = &Valimc.World.BlockRules.run(blocks, [], &1, [])
    assert %{skipped: 0} = run.(%{changes: %{{8, 64, 8} => 0}})
    put(max_chained_updates: 0)
    assert %{skipped: skipped} = run.(%{changes: %{{8, 64, 8} => 0}})
    assert skipped > 0
    put(max_chained_updates: -1)
    assert %{skipped: 0} = run.(%{changes: %{{8, 64, 8} => 0}})
  end

  test "entities are seen from a share of their distance" do
    alias Valimc.Session.EntitySight
    state = %{view: {{0, 0}, 10}, player: %{entity_id: 1, x: 0.0, z: 0.0}}
    on_exit(fn -> Replication.scale_entities(100) end)

    for {share, seen, unseen} <- [{100, 80.0, 81.0}, {50, 40.0, 41.0}, {1000, 160.0, 161.0}] do
      Replication.scale_entities(share)
      assert EntitySight.near?(EntitySight.me(state), seen, 0.0, 5)
      refute EntitySight.near?(EntitySight.me(state), unseen, 0.0, 5)
    end
  end

  test "who dies in a hardcore world only watches from then on" do
    {_ctx, client, pid} = flyer("Hardcore", 180_000)
    %{level: level} = Clock.snapshot().difficulty

    on_exit(fn ->
      Settings.put(hardcore: false)
      Clock.configure({:difficulty, level, true})
    end)

    :ok = Settings.put(hardcore: true)
    {_, login} = Valimc.Player.Packets.login(TestPlayer.state(pid).player)
    assert <<_::32, 1, _::binary>> = IO.iodata_to_binary(login)
    :ok = Clock.configure({:difficulty, 1, true})
    assert Clock.snapshot().difficulty.level == 3

    Valimc.TestConn.fall_damage(pid, 40.0)
    TestWait.until(fn -> TestPlayer.state(pid).life_stage == :dead end)
    Client.send_packet(client, :play, "client_command", <<0>>)

    TestWait.until(fn ->
      state = TestPlayer.state(pid)
      state.life_stage == :alive and state.player.game_mode.current == :spectator
    end)
  end
end
