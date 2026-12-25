defmodule Valimc.PlayerHandoffConnectionTest do
  # A hosted player's move between groups is two-phase (VMC-077s, VMC-077y):
  # the group lets it go only once the target holds it, and a group left with
  # nothing retires.
  use ExUnit.Case, async: false
  @moduletag :tcp
  alias Valimc.Data.EntityTypes
  alias Valimc.Player.{Advancements, ChunkView, Statistics}
  alias Valimc.Player.Advancements.Progress
  alias Valimc.Protocol.{Data, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.{TestConn, TestPlayer, TestScope, TestWait, TestWorld}
  alias Valimc.World.Region

  setup do
    ctx = TestPlayer.scope("Hand", {46_000, 760}, cleanup_radius: 3)
    # The test, not the regionizer, decides which group holds which section.
    TestScope.isolate(TestScope.neighborhood(ctx.key, 3), regionizer: false)
    TestPlayer.save(ctx, ctx.pose, Valimc.Menus.Inventory.new())
    {rx, rz} = ctx.key
    Map.merge(ctx, %{east: {rx + 1, rz}, east_pose: %{ctx.pose | x: ctx.pose.x + 128}})
  end

  defp group(pid), do: :sys.get_state(pid).owner
  defp registered?(uuid), do: Registry.lookup(Valimc.PlayerRegistry, uuid) != []

  test "a target that stops before adopting leaves the player with its group; a rejoin works",
       ctx do
    {client, pid} = TestPlayer.login(ctx)
    source = group(pid)
    {:ok, {target, _}} = TestWorld.owner(ctx.east)
    assert target != source

    # The target holds the player unread in its mailbox when it dies.
    :sys.suspend(target)
    :ok = TestConn.teleport(pid, ctx.east_pose)

    TestWait.until(fn ->
      {:messages, messages} = Process.info(target, :messages)
      Enum.any?(messages, &match?({:adopt, _, _, [], [_]}, &1))
    end)

    # A call made meanwhile goes on to the target too; the group runs it
    # once the player is its own again.
    turn =
      Task.async(fn ->
        TestConn.call(pid, fn s -> {:reply, :turned, %{s | player: %{s.player | yaw: 90.0}}} end)
      end)

    TestWait.until(fn ->
      {:messages, messages} = Process.info(target, :messages)

      Enum.any?(
        messages,
        &match?({:passed, _, {:"$gen_call", _, {:player_call, _, {:debug_call, _}}}}, &1)
      )
    end)

    TestScope.kill(target)
    assert Task.await(turn, 30_000) == :turned

    # The group resumes the player: still its own, then handed to the
    # section's new group once that loads.
    TestWait.until(fn ->
      owner = group(pid)

      owner != target and Process.alive?(owner) and
        Map.has_key?(:sys.get_state(owner).players, ctx.uuid)
    end)

    assert %{x: x, yaw: 90.0} = TestConn.state(pid).player
    assert x == ctx.east_pose.x
    TestWait.until(fn -> TestWorld.existing_owner(ctx.east) |> elem(0) == :ok end)
    TestWait.until(fn -> :sys.get_state(group(pid)).sections |> Map.has_key?(ctx.east) end)

    Client.close(client)
    TestWait.until(fn -> not registered?(ctx.uuid) end)

    {_client, pid} = TestPlayer.login(ctx)
    assert TestConn.state(pid).player.x == ctx.east_pose.x
  end

  test "a target that refuses runs nothing passed on; what was sent meanwhile happens once",
       ctx do
    {client, pid} = TestPlayer.login(ctx)
    source = group(pid)
    {:ok, {target, _}} = TestWorld.owner(ctx.east)
    assert target != source

    queued = fn match ->
      TestWait.until(fn ->
        {:messages, messages} = Process.info(target, :messages)
        Enum.any?(messages, match)
      end)
    end

    # The target's section has gone (a merge) by the time it reads the player.
    :sys.suspend(target)
    :ok = TestConn.teleport(pid, ctx.east_pose)
    queued.(&match?({:adopt, _, _, [], [_]}, &1))
    section = :sys.get_state(target).sections[ctx.east]
    :sys.replace_state(target, &%{&1 | sections: Map.delete(&1.sections, ctx.east)})

    turn =
      Task.async(fn ->
        TestConn.call(pid, fn s ->
          {:reply, :turned, %{s | player: %{s.player | yaw: s.player.yaw + 10.0}}}
        end)
      end)

    queued.(&match?({:passed, _, {:"$gen_call", _, {:player_call, _, _}}}, &1))
    :sys.resume(target)
    assert Task.await(turn, 30_000) == :turned

    # What the target sent back has arrived once each has answered.
    :sys.replace_state(target, &put_in(&1.sections[ctx.east], section))
    :sys.get_state(source)
    TestWait.until(fn -> group(pid) == target end)
    assert TestConn.state(pid).player.yaw == ctx.pose.yaw + 10.0
    Client.close(client)
  end

  test "a player rides its section's transfer; the group left with nothing retires", ctx do
    {client, pid} = TestPlayer.login(ctx)
    source = group(pid)
    {:ok, {target, _}} = TestWorld.owner(ctx.east)
    ref = Process.monitor(source)
    {:ok, [_]} = Region.hand_over(source, target)

    # The registration follows the player: only the target holds it.
    assert_receive {:DOWN, ^ref, :process, ^source, :normal}, 5_000
    TestWait.until(fn -> group(pid) == target end)
    assert [{^target, :hosted}] = Registry.lookup(Valimc.PlayerRegistry, ctx.uuid)

    Client.close(client)
    TestWait.until(fn -> not registered?(ctx.uuid) end)
  end

  test "what a connection sends before it learns of a move is passed on; the group waits for it",
       ctx do
    {client, pid} = TestPlayer.login(ctx)
    source = group(pid)
    {:ok, {target, _}} = TestWorld.owner(ctx.east)
    ref = Process.monitor(source)

    # The packet is in the connection's mailbox before the news of the move.
    :sys.suspend(pid)
    Client.send_packet(client, :play, "set_carried_item", <<4::16>>)

    TestWait.until(fn ->
      {:messages, messages} = Process.info(pid, :messages)
      Enum.any?(messages, &match?({:tcp, _, _}, &1))
    end)

    {:ok, [_]} = Region.hand_over(source, target)
    TestWait.until(fn -> Map.has_key?(:sys.get_state(target).players, ctx.uuid) end)
    refute_receive {:DOWN, ^ref, :process, ^source, _}, 200

    :sys.resume(pid)
    assert_receive {:DOWN, ^ref, :process, ^source, :normal}, 5_000
    assert group(pid) == target
    assert TestConn.state(pid).inventory.selected == 4
    Client.close(client)
  end

  test "a connection that dies lets the group its session left retire", ctx do
    {_client, pid} = TestPlayer.login(ctx)
    source = group(pid)
    {:ok, {target, _}} = TestWorld.owner(ctx.east)
    ref = Process.monitor(source)
    :sys.suspend(pid)
    {:ok, [_]} = Region.hand_over(source, target)
    TestWait.until(fn -> Map.has_key?(:sys.get_state(target).players, ctx.uuid) end)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^source, :normal}, 5_000
    TestWait.until(fn -> not registered?(ctx.uuid) end)
  end

  test "what another group counts for a player reaches it and outlives its session", ctx do
    {client, pid} = TestPlayer.login(ctx)
    {:ok, {other, _}} = TestWorld.owner(ctx.east)
    assert other != group(pid)
    zombies = {:killed, EntityTypes.id("minecraft:zombie")}

    :sys.replace_state(other, fn state ->
      for _ <- 1..3, do: Statistics.award(ctx.uuid, zombies)
      state
    end)

    killed = &Statistics.get(TestConn.state(&1), zombies)
    TestWait.until(fn -> killed.(pid) == 3 end)

    Client.close(client)
    TestWait.until(fn -> not registered?(ctx.uuid) end)
    {_client, pid} = TestPlayer.login(ctx)
    assert killed.(pid) == 3
  end

  # VMC-052c: what a player's arrow or spear does beyond its group's sections.
  test "what happens to a player in another group awards in its own", ctx do
    {_client, pid} = TestPlayer.login(ctx)
    {:ok, {other, _}} = TestWorld.owner(ctx.east)
    assert other != group(pid)

    :sys.replace_state(other, fn state ->
      Advancements.trigger(ctx.uuid, :spear_mobs, %{count: 5})
      state
    end)

    TestWait.until(fn ->
      TestConn.state(pid).advancements
      |> Progress.criteria("minecraft:adventure/spear_many_mobs")
      |> is_map_key("spear_many_mobs")
    end)
  end

  # VMC-097c: an owner whom another group hosts is not away.
  test "a wolf teleports to its owner in another group", ctx do
    alias Valimc.Entity.{Body, Store}
    TestScope.isolate([ctx.key, ctx.east], item_simulation: true)
    {_client, pid} = TestPlayer.login(ctx)
    {:ok, {other, _} = east} = TestWorld.owner(ctx.east)
    assert other != group(pid)
    TestScope.simulate(east, ctx.east)

    {:ok, wolf} = Body.new("minecraft:wolf")
    wolf = %{wolf | data: %{wolf.data | tame: true, owner: ctx.uuid}}
    %{x: x, y: y, z: z} = ctx.east_pose
    :ok = Region.drop_items(east, [Store.body_record(wolf, <<71::128>>, {x, y, z})])

    found = fn key ->
      with {:ok, owner} <- TestWorld.existing_owner(key),
           store = Valimc.TestRegion.section(owner).entities.store,
           {:ok, {_, id, _}} <- Store.find(store, <<71::128>>) do
        Store.record(store.entries[id])
      else
        _ -> nil
      end
    end

    record = TestWait.until(fn -> found.(ctx.key) end)
    refute record.data.sitting or record.data.ordered
    assert abs(record.x - ctx.pose.x) < 5 and abs(record.z - ctx.pose.z) < 5
    refute found.(ctx.east)
  end

  # Flies `steps` client ticks east at `speed` blocks each, reading what
  # arrives meanwhile: `{client, pose, owners seen, chunk events}`.
  defp fly(client, pid, pose, steps, speed, acc \\ {[], []})

  defp fly(client, _pid, pose, 0, _speed, {owners, events}),
    do: {client, pose, Enum.reverse(owners), Enum.reverse(events)}

  defp fly(client, pid, pose, steps, speed, {owners, events}) do
    pose = %{pose | x: pose.x + speed}

    client =
      client
      |> Client.send_packet(
        :play,
        "move_player_pos",
        <<pose.x::float-64, pose.y::float-64, pose.z::float-64, 0>>
      )
      |> Client.send_packet(:play, "client_tick_end", <<>>)

    {client, events} = drain(client, System.monotonic_time(:millisecond) + 10, events)
    owner = group(pid)
    owners = if match?([^owner | _], owners), do: owners, else: [owner | owners]
    fly(client, pid, pose, steps - 1, speed, {owners, events})
  end

  defp drain(client, until, events) do
    case Wire.next_frame(client.buffer, 2_097_152, client.threshold) do
      {:ok, id, body, rest} ->
        client = %{client | buffer: rest}
        name = Data.name(:play, :clientbound, id)
        client = Client.auto_reply(client, :play, name, body)

        event =
          case {name, body} do
            {"level_chunk_with_light", <<x::signed-32, z::signed-32, _::binary>>} ->
              {:chunk, {x, z}}

            {"forget_level_chunk", <<z::signed-32, x::signed-32>>} ->
              {:forget, {x, z}}

            {"set_chunk_cache_center", center} ->
              {:center, center(center)}

            {"player_position", _} ->
              :corrected

            {"respawn", _} ->
              :respawn

            _ ->
              nil
          end

        drain(client, until, if(event, do: [event | events], else: events))

      :more ->
        wait = until - System.monotonic_time(:millisecond)

        case wait > 0 && :gen_tcp.recv(client.socket, 0, wait) do
          {:ok, data} -> drain(%{client | buffer: client.buffer <> data}, until, events)
          _ -> {client, events}
        end
    end
  end

  defp center(body) do
    {x, rest} = Wire.take_varint(body)
    {z, _} = Wire.take_varint(rest)
    {signed(x), signed(z)}
  end

  defp signed(n), do: if(n >= 0x80000000, do: n - 0x100000000, else: n)

  test "flying across groups hands the player on without resetting the client's chunks", ctx do
    {client, pid} = TestPlayer.login(ctx)

    TestConn.replace(pid, fn s ->
      {_, s} = Valimc.Player.GameModes.set(s, :spectator)
      s
    end)

    start = Map.take(TestConn.state(pid).player, [:x, :y, :z])
    {client, pose, owners, events} = fly(client, pid, start, 400, 0.9)
    {_, events_after} = drain(client, System.monotonic_time(:millisecond) + 500, [])
    events = events ++ Enum.reverse(events_after)

    # Three groups held the player in turn; the client was never respawned
    # or corrected.
    assert length(owners) >= 3
    refute :respawn in events or :corrected in events
    assert TestConn.state(pid).player.x == pose.x

    # Every chunk the client forgot had left the view it was then told;
    # it ends with every chunk of its view.
    {_, distance} = TestConn.state(pid).view
    first = Valimc.Data.Grid.chunk_key(start.x, start.z)

    {center, loaded} =
      Enum.reduce(events, {first, MapSet.new(ChunkView.chunks({first, distance}))}, fn
        {:center, center}, {_, loaded} ->
          {center, loaded}

        {:forget, chunk}, {center, loaded} ->
          refute ChunkView.contains?({center, distance}, chunk)
          {center, MapSet.delete(loaded, chunk)}

        {:chunk, chunk}, {center, loaded} ->
          {center, MapSet.put(loaded, chunk)}

        _, acc ->
          acc
      end)

    assert center == Valimc.Data.Grid.chunk_key(pose.x, pose.z)
    assert MapSet.subset?(MapSet.new(ChunkView.chunks({center, distance})), loaded)
  end

  # The one watching used to see the other blink and lose its hurt colour
  # (VMC-097l): it was in no section's row for a moment.
  for {layout, together} <- [{"in one group", true}, {"between two groups", false}] do
    test "a player stepping over a section's border #{layout} is never removed for others", ctx do
      {rx, rz} = ctx.key
      border = (rx + 1) * 128
      z = rz * 128 + 60.5
      {:ok, {west, _}} = TestWorld.owner(ctx.key)
      {:ok, {east, _}} = TestWorld.owner(ctx.east)

      if unquote(together) do
        {:ok, _} = Region.hand_over(east, west)
        TestWait.until(fn -> elem(TestWorld.lookup(ctx.east), 0) == west end)
      end

      {watcher, watching} = flier("BorderB", %{ctx.pose | x: border - 4.0, y: 90.0, z: z + 3.0})
      chunk = Valimc.Data.Grid.chunk_key(border + 0.6, z)
      {_, watcher} = await(watcher, fn _ -> chunk in :sys.get_state(watching).chunks end)
      {walker, walking} = flier("BorderA", %{ctx.pose | x: border - 0.6, y: 90.0, z: z})
      id = TestConn.state(walking).player.entity_id
      tracked = fn _ -> is_map_key(:sys.get_state(watching).entity_replication.tracked, id) end
      {_, watcher} = await(watcher, tracked)

      Enum.reduce(1..40, walker, fn n, walker ->
        x = border + if(rem(n, 2) == 1, do: 0.6, else: -0.6)
        move = <<x::float-64, 90.0::float-64, z::float-64, 0>>
        Client.send_packet(walker, :play, "move_player_pos", move)
        Client.send_packet(walker, :play, "client_tick_end", <<>>)
        Process.sleep(40 + rem(n * 17, 60))
        Client.sync(walker)
      end)

      {packets, _} = packets(watcher)
      names = Enum.frequencies_by(packets, &elem(&1, 0))
      # It did see the other move.
      assert names["entity_position_sync"] > 20
      refute is_map_key(names, "remove_entities")
      refute is_map_key(names, "add_entity")
    end
  end

  # A creative player flying at `pose`.
  defp flier(prefix, pose) do
    name = prefix <> Integer.to_string(System.unique_integer([:positive]))
    {_, client} = Client.login(name)
    on_exit(fn -> Client.close(client) end)
    client = Client.load_world(client)
    Client.send_packet(client, :play, "player_loaded", <<>>)
    pid = Enum.find(Valimc.Player.PlayerList.all(), &(&1.name == name)).pid

    TestConn.replace(pid, fn state ->
      {_, state} = Valimc.Player.GameModes.set(state, :creative)
      put_in(state.player.abilities.flying, true)
    end)

    {Client.teleport(client, pid, pose), pid}
  end

  # Reads until `done` holds.
  defp await(client, done) do
    {packets, client} = packets(client)

    if done.(packets) do
      # What was on its way when it held.
      packets(client)
    else
      Process.sleep(20)
      await(client, done)
    end
  end

  # The packets sent so far.
  defp packets(client) do
    Client.send_packet(client, :play, "ping_request", <<9::64>>)
    packets(client, [])
  end

  defp packets(client, acc) do
    {id, body, client} = Client.read(client)

    case Data.name(:play, :clientbound, id) do
      "pong_response" when body == <<9::64>> -> {Enum.reverse(acc), client}
      name -> packets(Client.auto_reply(client, :play, name, body), [{name, body} | acc])
    end
  end
end
