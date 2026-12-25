defmodule Valimc.SignedChatTest do
  @moduledoc "Signed chat (VMC-009): what a client saw, a player's chain, and both in play."
  use ExUnit.Case, async: false
  alias Valimc.Protocol.{SignedChat, Wire}
  alias Valimc.Session.{ChatChain, ChatWindow}
  alias Valimc.TestClient, as: Client

  setup_all do
    %{services: :public_key.generate_key({:rsa, 2048, 65537})}
  end

  setup %{services: services} do
    previous = SignedChat.services_keys()
    SignedChat.put_services_keys([public(services)])

    on_exit(fn ->
      SignedChat.put_services_keys(previous)
      Application.put_env(:valimc, :online_mode, false)
    end)
  end

  defp public(key), do: {:RSAPublicKey, elem(key, 2), elem(key, 3)}

  # A player's key, signed for `uuid` with the services' key.
  defp session(services, uuid, opts \\ []) do
    key = :public_key.generate_key({:rsa, 2048, 65537})

    {:SubjectPublicKeyInfo, der, _} =
      :public_key.pem_entry_encode(:SubjectPublicKeyInfo, public(key))

    expires = System.os_time(:millisecond) + Keyword.get(opts, :lasts, 3_600_000)
    signature = :public_key.sign([uuid, <<expires::64>>, der], :sha, services)
    data = %{id: :crypto.strong_rand_bytes(16), expires: expires, key: der, signature: signature}
    Map.put(data, :private, key)
  end

  defp data(session), do: Map.delete(session, :private)

  defp message(session, uuid, index, content, opts \\ []) do
    message = %SignedChat{
      sender: uuid,
      session: session.id,
      index: index,
      content: content,
      time: opts[:time] || System.os_time(:millisecond),
      salt: -7,
      seen: opts[:seen] || []
    }

    covered = [
      <<1::32>>,
      uuid,
      session.id,
      <<index::32, message.salt::signed-64, div(message.time, 1000)::64>>,
      <<byte_size(content)::32>>,
      content,
      <<length(message.seen)::32>>,
      message.seen
    ]

    %{message | signature: :public_key.sign(covered, :sha256, session.private)}
  end

  defp signature(n), do: :binary.copy(<<n>>, 256)

  defp outgoing(signature, seen \\ []) do
    message = %SignedChat{sender: <<0::128>>, content: "", signature: signature, seen: seen}
    SignedChat.outgoing(message, SignedChat.bound("minecraft:chat", Valimc.Text.literal("a")))
  end

  defp sent(window, signatures) do
    Enum.reduce(signatures, window, fn n, window ->
      elem(ChatWindow.deliver(window, outgoing(signature(n))), 1)
    end)
  end

  describe "what a client saw" do
    test "is named by its window's places, once and for all" do
      window = sent(%ChatWindow{}, [1, 2, 3])
      # The window's last three places, of which it saw the first and the third.
      bits = Bitwise.bsl(0b101, 17)
      assert {:ok, seen, window} = ChatWindow.update(window, {3, bits, 0})
      assert seen == [signature(1), signature(3)]
      assert {:ok, ^seen, window} = ChatWindow.update(window, {0, bits, 0})
      # Not the ignored one after all, nor one of those it saw no more.
      assert :error = ChatWindow.update(window, {0, Bitwise.bsl(0b111, 17), 0})
      assert :error = ChatWindow.update(window, {0, Bitwise.bsl(0b100, 17), 0})
      assert :error = ChatWindow.update(window, {1, 0, 0})
    end

    test "must have been sent, and match its checksum" do
      window = sent(%ChatWindow{}, [1])
      bits = Bitwise.bsl(1, 19)
      assert :error = ChatWindow.update(window, {2, 0, 0})
      assert :error = ChatWindow.update(window, {-1, 0, 0})
      assert :error = ChatWindow.update(window, {0, bits, 0})
      assert :error = ChatWindow.update(window, {1, Bitwise.bsl(1, 20), 0})
      checksum = SignedChat.checksum([signature(1)])
      assert {:ok, [_], _} = ChatWindow.update(window, {1, bits, checksum})
      assert :error = ChatWindow.update(window, {1, bits, Bitwise.bxor(checksum, 2)})
    end

    test "is kept to what the client may not have acknowledged yet" do
      window = sent(%ChatWindow{}, Enum.map(1..4076, &rem(&1, 250)))
      refute ChatWindow.overrun?(window)
      assert ChatWindow.overrun?(sent(window, [255]))
      # The same message twice in a row counts once, as at the client.
      refute ChatWindow.overrun?(sent(window, [rem(4076, 250)]))
    end
  end

  describe "a player's chain" do
    setup %{services: services} do
      uuid = :crypto.strong_rand_bytes(16)
      session = session(services, uuid)
      {:ok, chain} = ChatChain.open(%ChatChain{}, data(session), uuid)
      %{uuid: uuid, session: session, chain: chain}
    end

    defp said(chain, message),
      do: ChatChain.unpack(chain, message.sender, message.signature, message)

    test "takes its messages in order", %{uuid: uuid, session: session, chain: chain} do
      first = message(session, uuid, 0, "é one", seen: [signature(9)])
      assert {:ok, ^first, chain} = said(chain, first)
      assert {:ok, _, chain} = said(chain, message(session, uuid, 1, "two"))
      # Not signed: refused, and the chain holds.
      assert {:error, "chat.disabled.missingProfileKey", ^chain} =
               ChatChain.unpack(chain, uuid, nil, first)

      # One left out breaks it for good.
      gap = message(session, uuid, 3, "four")
      assert {:error, "chat.disabled.invalid_signature", chain} = said(chain, gap)
      next = message(session, uuid, 2, "three")
      assert {:error, "chat.disabled.chain_broken", _} = said(chain, next)
    end

    test "refuses changed text and older times", context do
      %{uuid: uuid, session: session, chain: chain} = context
      message = message(session, uuid, 0, "yes")

      assert {:error, "chat.disabled.invalid_signature", _} =
               said(chain, %{message | content: "no"})

      {:ok, _, chain} = said(chain, message)
      old = message(session, uuid, 1, "before", time: message.time - 1)
      assert {:error, "chat.disabled.out_of_order_chat", _} = said(chain, old)
    end

    test "needs a key of Mojang's that lasts", context do
      %{uuid: uuid, session: session, chain: chain, services: services} = context
      forged = session(:public_key.generate_key({:rsa, 2048, 65537}), uuid)
      open = &ChatChain.open(&1, data(&2), uuid)
      invalid = {:error, "multiplayer.disconnect.invalid_public_key_signature"}
      assert open.(%ChatChain{}, forged) == invalid
      assert ChatChain.open(%ChatChain{}, data(session), <<1::128>>) == invalid
      assert open.(chain, session) == :same

      assert open.(chain, session(services, uuid, lasts: 1000)) ==
               {:error, "multiplayer.disconnect.expired_public_key"}

      over = session(services, uuid, lasts: -1000)
      {:ok, expired} = open.(%ChatChain{}, over)

      assert {:error, "chat.disabled.expiredProfileKey", ^expired} =
               said(expired, message(over, uuid, 0, "late"))

      SignedChat.put_services_keys(nil)
      assert open.(%ChatChain{}, session) == :unavailable
    end
  end

  # ---- in play ----

  defp name(label), do: "#{label}#{System.unique_integer([:positive]) |> rem(100_000)}"

  defp join(name) do
    {uuid, client} = Client.login(name)
    on_exit(fn -> Client.close(client) end)
    {uuid, Client.load_world(client)}
  end

  defp open(client, session) do
    key = [Wire.varint(byte_size(session.key)), session.key]
    signature = [Wire.varint(byte_size(session.signature)), session.signature]
    payload = [session.id, <<session.expires::64>>, key, signature]
    Client.send_packet(client, :play, "chat_session_update", payload)
  end

  defp chat(client, message, update \\ <<0, 0::24, 0>>) do
    signature = if message.signature, do: [1, message.signature], else: [0]
    times = <<message.time::64, message.salt::signed-64>>
    payload = [Wire.string(message.content), times, signature, update]
    Client.send_packet(client, :play, "chat", payload)
  end

  defp hear(client) do
    {body, client} = Client.await(client, :play, "player_chat")
    {number, <<sender::binary-size(16), rest::binary>>} = Wire.take_varint(body)
    {index, <<signed, rest::binary>>} = Wire.take_varint(rest)

    {signature, rest} =
      if signed == 1, do: :erlang.split_binary(rest, 256), else: {nil, rest}

    {content, <<_time::64, _salt::64, rest::binary>>} = Wire.take_string(rest)
    {count, rest} = Wire.take_varint(rest)

    message = %{
      number: number,
      sender: sender,
      index: index,
      signature: signature,
      content: content,
      seen: count,
      rest: rest
    }

    {message, client}
  end

  defp told(client, key) do
    {body, client} = Client.await(client, :play, "system_chat")
    if :binary.match(body, key) == :nomatch, do: told(client, key), else: client
  end

  @tag :tcp
  test "signed messages reach every player with their signatures", %{services: services} do
    {uuid, a} = join(name("Signs"))
    {_, b} = join(name("Reads"))
    session = session(services, uuid)
    a = open(a, session)

    # Everyone gets the key, before the messages it signed.
    info = fn body -> :binary.match(body, session.key) != :nomatch end
    {body, b} = Client.await(b, :play, "player_info_update")
    assert info.(body)

    first = message(session, uuid, 0, "one")
    a = chat(a, first)
    {heard, a} = hear(a)
    assert %{number: 0, sender: ^uuid, index: 0, content: "one", seen: 0} = heard
    assert heard.signature == first.signature
    {^heard, b} = hear(b)

    # The second covers the first, which clients know by its place.
    seen = [first.signature]
    second = message(session, uuid, 1, "two", seen: seen)
    a = chat(a, second, <<1, Bitwise.bsl(1, 19)::little-24, SignedChat.checksum(seen)>>)
    {heard, a} = hear(a)
    assert %{number: 1, index: 1, content: "two", seen: 1, rest: <<1, _::binary>>} = heard
    {_, b} = hear(b)

    # A signed command's text is the player's message too.
    third = message(session, uuid, 2, "three", seen: seen)

    a =
      Client.send_packet(a, :play, "chat_command_signed", [
        Wire.string("say three"),
        <<third.time::64, third.salt::signed-64, 1>>,
        Wire.string("message"),
        third.signature,
        <<0, Bitwise.bsl(1, 19)::little-24, 0>>
      ])

    {heard, a} = hear(a)
    assert %{index: 2, content: "three"} = heard

    # Someone who joins later gets the key as well.
    {_, c} = Client.login(name("Later"))
    on_exit(fn -> Client.close(c) end)

    Enum.reduce_while(1..20, c, fn _, c ->
      {body, c} = Client.await(c, :play, "player_info_update")
      if info.(body), do: {:halt, c}, else: {:cont, c}
    end)

    # A message it never got ends the connection that says it saw it.
    chat(a, message(session, uuid, 3, "four"), <<9, 0::24, 0>>)
    {body, _} = Client.await(a, :play, "disconnect")
    assert :binary.match(body, "chat_validation_failed") != :nomatch
    _ = b
  end

  @tag :tcp
  test "without a key a message goes unsigned, or not where chat must be signed" do
    {uuid, a} = join(name("Plain"))
    plain = %SignedChat{sender: uuid, content: "plain", time: 0}
    {heard, a} = a |> chat(plain) |> hear()
    assert %{sender: ^uuid, signature: nil, content: "plain"} = heard

    Application.put_env(:valimc, :online_mode, true)
    a = a |> chat(plain) |> told("chat.disabled.missingProfileKey")
    a = Client.send_packet(a, :play, "chat_command", Wire.string("say hi"))
    a = told(a, "chat.disabled.invalid_command_signature")
    # Nothing to sign in this one, nor behind a command that starts over.
    a = Client.send_packet(a, :play, "chat_command", Wire.string("execute run say hi"))
    {_, _} = Client.await(a, :play, "disguised_chat")
  end

  @tag :tcp
  test "a client's settings show at the others and choose what it is sent" do
    {_, a} = join(name("Looks"))
    {_, b} = join(name("Sees"))

    settings = fn visibility, parts, hand ->
      [Wire.string("en_us"), <<2, visibility, 1, parts, hand, 0, 1, 0>>]
    end

    # The hat, the left hand, and no chat of players.
    a = Client.send_packet(a, :play, "client_information", settings.(1, 0x41, 0))
    {body, b} = Client.await(b, :play, "player_info_update")
    assert <<0x80, 1, _::binary-size(16), 1>> = body

    main_hand = Valimc.Data.EntityTypes.field(:main_hand)
    skin = Valimc.Data.EntityTypes.field(:skin_parts)

    model =
      <<main_hand["index"], main_hand["serializer"], 0, skin["index"], skin["serializer"], 0x41>>

    Enum.reduce_while(1..50, b, fn _, b ->
      {body, b} = Client.await(b, :play, "set_entity_data")
      if :binary.match(body, model) == :nomatch, do: {:cont, b}, else: {:halt, :seen}
    end)
    |> then(&assert &1 == :seen)

    # Its own message is not sent to it, the answer to a command is.
    a = Client.send_packet(a, :play, "chat_command", Wire.string("say hidden"))
    a = Client.send_packet(a, :play, "chat_command", Wire.string("list"))
    {names, a} = until(a, "system_chat", "commands.list.players")
    refute "disguised_chat" in names

    # With chat hidden it cannot speak either.
    a = Client.send_packet(a, :play, "client_information", settings.(2, 0x41, 0))
    a = chat(a, %SignedChat{content: "nobody hears", time: 0})
    told(a, "chat.disabled.options")
  end

  defp until(client, name, text, names \\ []) do
    {id, body, client} = Client.read(client)
    packet = Valimc.Protocol.Data.name(:play, :clientbound, id)
    client = Client.auto_reply(client, :play, packet, body)

    if packet == name and :binary.match(body, text) != :nomatch,
      do: {names, client},
      else: until(client, name, text, [packet | names])
  end
end
