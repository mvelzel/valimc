defmodule Valimc.EncryptedConnectionTest do
  use ExUnit.Case, async: false
  @moduletag :tcp
  alias Valimc.TestClient, as: Client
  alias Valimc.Player.PlayerList
  alias Valimc.Protocol.{Data, Wire}

  setup do
    previous = Valimc.config(:encrypt_login)
    Application.put_env(:valimc, :encrypt_login, true)
    on_exit(fn -> Application.put_env(:valimc, :encrypt_login, previous) end)
    :ok
  end

  defp gone(pid, name) do
    Valimc.TestWait.until(fn -> not Process.alive?(pid) end)
    assert_no_lease(pid, name)
  end

  defp assert_no_lease(pid, name) do
    assert PlayerList.get(pid) == :error

    Valimc.TestWait.until(fn ->
      Registry.lookup(Valimc.PlayerRegistry, Valimc.Data.UUID.offline(name)) == []
    end)
  end

  defp login(name) do
    {client, answer, keys} = Client.begin_key(name)
    client = client |> Client.send_packet(:login, "key", answer) |> Client.encrypt(keys)
    Client.login_session(client, name)
  end

  test "an answer in pieces, then encrypted configuration, chunks and commands beside a peer" do
    name = "EncryptedOne"
    {client, answer, keys} = Client.begin_key(name)
    pid = Client.connection(name)
    assert_no_lease(pid, name)
    frame = IO.iodata_to_binary(Wire.frame(Data.id(:login, :serverbound, "key"), answer, nil))
    for <<byte <- frame>>, do: :ok = :gen_tcp.send(client.socket, <<byte>>)
    {uuid, client} = Client.login_session(Client.encrypt(client, keys), name)
    client = Client.load_world(client)
    assert uuid == Valimc.Data.UUID.offline(name)
    assert Valimc.TestConn.state(pid).cipher.owner == pid
    {_uuid, peer} = login("EncryptedTwo")
    client = Client.send_packet(client, :play, "chat_command", Wire.string("stats"))
    {body, client} = Client.await_stats(client)
    assert byte_size(body) > 0
    Client.close(peer)
    Client.close(client)
  end

  test "a wrong, unasked or repeated answer ends the login without a lease" do
    name = "BadEncryption"
    {client, answer, _keys} = Client.begin_key(name)
    pid = Client.connection(name)
    <<start::binary-size(byte_size(^answer) - 1), last>> = answer

    client =
      Client.send_packet(client, :login, "key", <<start::binary, Bitwise.bxor(last, 1)>>)

    {_body, _} = Client.await(client, :login, "login_disconnect")
    gone(pid, name)
    Client.close(client)

    client = Client.connect()

    Client.send_packet(client, :handshake, "intention", [
      Wire.varint(Valimc.protocol_version()),
      Wire.string("localhost"),
      <<25565::16, 2>>
    ])

    client = Client.send_packet(client, :login, "key", answer)
    {_body, _} = Client.await(client, :login, "login_disconnect")
    Client.close(client)

    name = "CryptoReplay"
    {client, answer, _keys} = Client.begin_key(name)
    pid = Client.connection(name)
    client = Client.send_packet(client, :login, "key", answer)
    {<<1>>, client} = Client.await(client, :login, "apply_options")
    client = Client.send_packet(client, :login, "key", answer)
    {_body, _} = Client.await(client, :login, "login_disconnect")
    gone(pid, name)
    Client.close(client)
  end
end
