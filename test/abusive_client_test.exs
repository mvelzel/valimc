defmodule Valimc.AbusiveClientTest do
  # VMC-057a: what one client sends costs itself, not the players around it.
  use ExUnit.Case, async: false
  @moduletag :tcp

  alias Valimc.Net.{Link, Listener}
  alias Valimc.Player.{CreativeInventory, PlayerList}
  alias Valimc.Protocol.{Data, ItemTypes, Wire}
  alias Valimc.TestClient, as: Client

  defp login(prefix) do
    name = prefix <> Integer.to_string(System.unique_integer([:positive]))
    {_, client} = Client.login(name)
    on_exit(fn -> Client.close(client) end)
    pid = Enum.find(PlayerList.all(), &(&1.name == name)).pid
    {client, pid}
  end

  defp frames(name, payload, count),
    do:
      List.duplicate(
        Wire.frame(
          Data.id(:play, :serverbound, name),
          payload,
          Valimc.config(:compression_threshold)
        ),
        count
      )

  # A pickup's owner call, say, that another process does not answer; and an
  # item the save cannot encode, which throws where the session ends too.
  for router <- [:Exits, :Throws] do
    test "a session that fails (#{router}) ends alone, not with its group" do
      {healthy, healthy_pid} = login("Calm")
      {_bad, pid} = login("Fails")
      state = :sys.get_state(pid)
      assert :sys.get_state(healthy_pid).owner == state.owner
      ref = Process.monitor(pid)
      router = Module.concat(__MODULE__, unquote(router))
      Valimc.TestConn.replace(pid, fn session -> %{session | router: router} end)
      send(state.owner, {:player, state.player.uuid, :anything})

      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
      assert Process.alive?(state.owner)
      Client.barrier(healthy)
    end
  end

  test "a burst over the packet rate waits; the connection stays and all of it is handled" do
    {client, pid} = login("Burst")
    limit = Valimc.config(:packets_per_second)

    Client.send_raw(client, [
      frames("player_input", <<0>>, limit * 2),
      frames("player_input", <<32>>, 1)
    ])

    Valimc.TestWait.until(fn -> :sys.get_state(pid).inputs >= limit * 2 + 1 end)
    Client.barrier(client)
    assert Process.alive?(pid)
  end

  test "a client's packets wait at the client while its group has a window of them" do
    {client, pid} = login("Window")
    Client.barrier(client)
    %{owner: owner} = :sys.get_state(pid)
    :sys.suspend(owner)

    on_exit(fn -> if Process.alive?(owner), do: :sys.resume(owner) end)
    Client.send_raw(client, frames("player_input", <<0>>, 300))
    Valimc.TestWait.until(fn -> Link.window_full?(:sys.get_state(pid)) end)
    Process.sleep(100)
    state = :sys.get_state(pid)
    assert state.inputs - state.inputs_handled == 64
    assert byte_size(state.buffer) > 0

    :sys.resume(owner)
    Valimc.TestWait.until(fn -> :sys.get_state(pid).buffer == "" end)
    Client.barrier(client)
  end

  test "input that used up the player's share of the group's time is answered later" do
    {_client, pid} = login("Slow")
    session = %{connection: self(), input_spent: 50_000, input_held: nil, phase: :play}
    {:noreply, session} = Valimc.Session.Messages.info({:input_mark, {32, 0}}, session)
    assert session.input_held == {32, 0}
    refute_received {:input_mark, _, _}

    {:noreply, free} =
      Valimc.Session.Messages.info({:input_mark, {64, 0}}, %{session | input_spent: 100})

    assert free.input_held == nil
    assert_received {:input_mark, {64, 0}, _}

    # The player's ticks pay it off.
    Valimc.TestConn.replace(pid, &%{&1 | input_spent: 50_000, input_held: {7, 0}})
    Valimc.TestWait.until(fn -> :sys.get_state(pid).inputs_handled == 7 end)
  end

  test "creative items are decoded before the group, and only looked at in creative" do
    raw = <<10, 0>>

    payload =
      IO.iodata_to_binary([
        <<36::signed-16, 1>>,
        Wire.varint(ItemTypes.id("stone")),
        <<1, 0>>,
        Wire.varint(ItemTypes.component_id("custom_data")),
        Wire.varint(byte_size(raw)),
        raw
      ])

    assert {36, {:ok, %{item_id: _}}} = CreativeInventory.decode_slot(payload)
  end

  test "the view distance changes at most once a second" do
    {client, pid} = login("Views")

    information = fn distance ->
      <<5, "en_us", distance, 0, 1, 127, 1, 0, 1, 0>>
    end

    for distance <- [3, 4, 5, 6],
        do: Client.send_packet(client, :play, "client_information", information.(distance))

    Client.barrier(client)
    state = :sys.get_state(pid)
    assert state.requested_view_distance == 3
    assert state.next_view_distance == 6
    Valimc.TestWait.until(fn -> :sys.get_state(pid).requested_view_distance == 6 end)
  end

  test "one public address has a limited number of connections before play" do
    address = {203, 0, 113, 9}
    limit = Valimc.config(:max_logins_per_address)
    for _ <- 2..limit, do: Registry.register(Valimc.PendingLogins, address, nil)
    assert Listener.admits?(address)
    Registry.register(Valimc.PendingLogins, address, nil)
    refute Listener.admits?(address)
    assert Listener.admits?({203, 0, 113, 10})

    for local <- [{127, 0, 0, 1}, {172, 17, 0, 1}, {0, 0, 0, 0, 0, 0, 0, 1}] do
      for _ <- 0..limit, do: Registry.register(Valimc.PendingLogins, local, nil)
      assert Listener.admits?(local)
    end
  end

  test "a status is answered once per connection" do
    client = Client.connect()

    Client.send_packet(client, :handshake, "intention", [
      Wire.varint(Valimc.protocol_version()),
      Wire.string("localhost"),
      <<25565::16, 1>>
    ])

    Client.send_packet(client, :status, "status_request", <<>>)
    {0, _, client} = Client.read(client)
    Client.send_packet(client, :status, "status_request", <<>>)
    assert {:error, :closed} = :gen_tcp.recv(client.socket, 0, 15_000)
  end

  test "strings are limited in Java characters" do
    assert {"éé", ""} = Wire.take_string(IO.iodata_to_binary(Wire.string("éé")), 2)
    assert {"😀", ""} = Wire.take_string(IO.iodata_to_binary(Wire.string("😀")), 2)

    assert_raise ArgumentError, fn ->
      Wire.take_string(IO.iodata_to_binary(Wire.string("😀a")), 2)
    end
  end

  test "a warning is logged a limited number of times a minute" do
    alias Valimc.Data.LogLimit
    assert Enum.map(1..3, fn _ -> LogLimit.count(:test_kind, 1) end) == [1, 2, 3]
    assert LogLimit.count(:test_kind, 2) == 1
  end

  defmodule Exits do
    @moduledoc false
    def dispatch(_message, _session), do: GenServer.call(:nobody_here, :ping)
    def claims?(_session, _message), do: false
    def movable?(_session), do: false
    def terminate(session), do: session
  end

  defmodule Throws do
    @moduledoc false
    def dispatch(_message, _session), do: throw({:item_error, :invalid_component_value})
    def claims?(_session, _message), do: false
    def movable?(_session), do: false
    def terminate(_session), do: throw({:item_error, :invalid_component_value})
  end
end
