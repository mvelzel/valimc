defmodule Valimc.ServerSettingsTest do
  # What `server.properties` changes of a running server (VMC-010h); how it reads is
  # checked against vanilla (stage `server_settings`).
  use ExUnit.Case, async: false
  @moduletag :tcp
  alias Valimc.Admin.Properties
  alias Valimc.Net.{Query, Status}
  alias Valimc.Protocol.Wire
  alias Valimc.TestClient, as: Client

  setup do
    before = Application.get_all_env(:valimc)

    on_exit(fn ->
      Application.put_all_env(valimc: before)
      Status.changed()
    end)

    Status.changed()
  end

  defp status(client) do
    Client.send_raw(client, Wire.frame(0, [Wire.varint(777), Wire.string("h"), <<1::16, 1>>]))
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

    Application.put_env(:valimc, :enable_status, false)
    client = Client.connect()
    Client.send_raw(client, Wire.frame(0, [Wire.varint(777), Wire.string("h"), <<1::16, 1>>]))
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
          for _ <- 1..20, do: Client.send_packet(client, :play, "ping_request", <<7::64>>)
          drained?(client.socket)
        end)
      end)

    assert log =~ "exceeded rate-limit"
  end

  # Whether the server closed the socket, with what it had sent read away.
  defp drained?(socket) do
    case :gen_tcp.recv(socket, 0, 100) do
      {:ok, _} -> drained?(socket)
      {:error, reason} -> reason == :closed
    end
  end
end
