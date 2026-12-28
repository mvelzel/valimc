defmodule Valimc.Net.Serverbound do
  @moduledoc "Serverbound packet handling for every protocol phase, routed to the owning domain modules (VMC-069)."

  require Logger
  alias Valimc.Data.NBT
  alias Valimc.Protocol.{Data, Encryption, Packets, SignedChat, Wire}
  alias Valimc.Session.ChatWindow
  alias Valimc.Text.Identifier

  alias Valimc.Net.{Address, LoginFlow, Welcome}

  import Valimc.Protocol.Codec,
    only: [send_packets: 2, crypt_bytes: 3, reject: 2]

  def handle_packet(%{phase: :handshake} = state, 0, payload) do
    {version, payload} = Wire.take_varint(payload)
    {host, payload} = Wire.take_string(payload, 1024)
    <<_port::16, payload::binary>> = payload
    {intent, <<>>} = Wire.take_varint(payload)
    if not Address.accepted?(host), do: throw({:disconnect, :connection_rejected})

    case intent do
      1 ->
        # `enable-status` off: closed without a word.
        if not Valimc.config(:enable_status), do: throw({:disconnect, :status_ignored})
        %{state | phase: :status, protocol: version}

      intent when intent in [2, 3] ->
        state = %{state | phase: :login, protocol: version, step: :hello}

        if version != Valimc.protocol_version(),
          do: reject(state, Valimc.Text.message(outdated(version), [Valimc.version()]))

        # A transfer (`/transfer` on another server) needs `accepts-transfers`.
        if intent == 3 and not Valimc.config(:accepts_transfers),
          do:
            reject(
              state,
              Valimc.Text.encode(
                Valimc.Text.translatable("multiplayer.disconnect.transfers_disabled")
              )
            )

        state

      _ ->
        reject(state, "Unsupported handshake intent")
    end
  end

  # One answer per connection, as vanilla.
  def handle_packet(%{phase: :status, step: :answered}, 0, <<>>),
    do: throw({:disconnect, :status_complete})

  def handle_packet(%{phase: :status} = state, 0, <<>>) do
    response = Valimc.Net.Status.response()
    send_packets(state, [Packets.packet("status_response", Wire.string(response), :status)])
    %{state | step: :answered}
  end

  def handle_packet(%{phase: :status} = state, 1, <<token::64>>) do
    send_packets(state, [Packets.packet("pong_response", <<token::64>>, :status)])
    throw({:disconnect, :status_complete})
  end

  def handle_packet(%{phase: :login, step: :hello} = state, 0, payload) do
    {name, <<_provided_uuid::binary-size(16)>>} = Wire.take_string(payload, 16)

    if not Regex.match?(~r/\A[A-Za-z0-9_]{1,16}\z/, name),
      do: reject(state, "Invalid player name")

    if state.encryption_requested do
      exchange = Encryption.offer(state.online_mode)
      send_packets(state, [Encryption.key_packet(exchange)])
      %{state | step: :key, login_name: name, key_exchange: exchange}
    else
      LoginFlow.start_player_login(state, name)
    end
  end

  def handle_packet(%{phase: :login, step: :key} = state, 1, payload) do
    case Encryption.accept(state.key_exchange, state.login_name, payload) do
      {:ok, keys} ->
        state = %{state | key_exchange: nil, keys: keys}

        if state.online_mode,
          do: LoginFlow.authenticate(state),
          else: LoginFlow.apply_encryption(state)

      _ ->
        reject(state, "Invalid login encryption response")
    end
  end

  # From here on the client encrypts, and reads only what is encrypted.
  def handle_packet(%{phase: :login, step: :options} = state, 5, <<>>) do
    cipher = Encryption.new(state.keys)

    LoginFlow.start_player_login(
      %{
        state
        | cipher: cipher,
          keys: nil,
          profile: nil,
          buffer: crypt_bytes(cipher, :decrypt, state.buffer)
      },
      state.login_name,
      state.profile
    )
  end

  # Both sides compress from here on.
  def handle_packet(%{phase: :login, step: :ack} = state, 3, <<>>),
    do: Welcome.greet(%{state | threshold: Valimc.config(:compression_threshold)})

  def handle_packet(%{phase: :configuration} = state, id, payload) do
    case {Data.name(:configuration, :serverbound, id), state.step} do
      {"select_known_packs", :known_packs} ->
        {count, payload} = Wire.take_varint(payload)

        if count != 1,
          do: reject(state, "The vanilla #{Valimc.version()} core data pack is required")

        {namespace, payload} = Wire.take_string(payload)
        {pack_id, payload} = Wire.take_string(payload)
        {version, <<>>} = Wire.take_string(payload)

        if {namespace, pack_id, version} != {"minecraft", "core", Valimc.version()},
          do: reject(state, "The vanilla #{Valimc.version()} core data pack is required")

        send_packets(state, Packets.configuration())
        Welcome.next(state)

      {"accept_code_of_conduct", :code_of_conduct} when payload == <<>> ->
        Welcome.next(state, :code_of_conduct)

      {"resource_pack", _} ->
        Welcome.pack_answer(state, payload)

      {"keep_alive", _} ->
        case {payload, state.keepalive} do
          {<<id::signed-64>>, {id, _sent}} -> %{state | keepalive: nil}
          _ -> reject(state, "Invalid keepalive")
        end

      {"finish_configuration", :finish} when payload == <<>> ->
        LoginFlow.enter_world(state)

      {"client_information", _} ->
        Valimc.Session.Play.client_information(state, payload)

      {"custom_payload", _} ->
        state

      {"custom_click_action", _} ->
        custom_click(state, payload)

      {"cookie_response", _} ->
        unasked(state)

      _ ->
        reject(state, "Unexpected configuration packet")
    end
  end

  # In play the session runs at its owner (VMC-077i3): the connection keeps
  # keepalives, chunk acknowledgements and the client's view distance, and
  # forwards every other packet in order, the client's settings too.
  def handle_packet(%{phase: :play, owner: owner} = state, id, payload) when owner != nil do
    case Data.name(:play, :serverbound, id) do
      "keep_alive" ->
        Valimc.Session.Play.packet(state, "keep_alive", payload)

      "chunk_batch_received" ->
        Valimc.Session.Play.packet(state, "chunk_batch_received", payload)

      "client_information" ->
        state
        |> Valimc.Session.Play.packet("client_information", payload)
        |> Valimc.Net.Link.forward_input(id, payload)

      "resource_pack" ->
        Welcome.pack_answer(state, payload)

      "custom_click_action" ->
        custom_click(state, payload)

      "cookie_response" ->
        unasked(state)

      nil ->
        reject(state, "Unknown packet ID")

      # Decoded here: it may hold megabytes (VMC-057a).
      "set_creative_mode_slot" ->
        slot = Valimc.Player.CreativeInventory.decode_slot(payload)
        Valimc.Net.Link.forward_input(state, id, slot)

      # What the client has seen is its connection's; the session gets the
      # message with the signatures it covers (VMC-009).
      "chat" ->
        seen(state, id, SignedChat.take_chat(payload))

      "chat_command_signed" ->
        seen(state, id, SignedChat.take_command(payload))

      "chat_ack" ->
        case ChatWindow.advance(state.chat_window, SignedChat.take_ack(payload)) do
          {:ok, window} -> %{state | chat_window: window}
          :error -> chat_invalid(state)
        end

      _ ->
        Valimc.Net.Link.forward_input(state, id, payload)
    end
  end

  def handle_packet(%{phase: :play} = state, id, payload),
    do: Valimc.Session.Play.handle(state, id, payload)

  def handle_packet(state, _, _), do: reject(state, "Unexpected protocol state")

  # What vanilla lets a `custom` click hold.
  @clicked %{bytes: 32_768, nodes: 4096, depth: 16, duplicates: :replace}

  # A `custom` action of a dialog or a text (VMC-054b): vanilla logs it and does no more.
  defp custom_click(state, payload) do
    {id, payload} = Wire.take_string(payload)
    {size, payload} = Wire.take_varint(payload)

    with true <- size in 0..65_536 and size == byte_size(payload),
         {:ok, id} <- Identifier.parse(id),
         {:ok, held} <- held(payload) do
      Logger.debug(fn -> "Custom click action #{id} with #{inspect(held, limit: 20)}" end)
      state
    else
      _ -> reject(state, "Invalid custom click action")
    end
  end

  defp held(<<0>>), do: {:ok, nil}
  defp held(payload), do: NBT.decode(payload, @clicked)

  # Nobody here asks a client for a cookie.
  defp unasked(state),
    do: reject(state, Valimc.Text.message("multiplayer.disconnect.unexpected_query_response"))

  # The older clients have other names for it.
  defp outdated(version) when version < 754, do: "multiplayer.disconnect.outdated_client"
  defp outdated(_version), do: "multiplayer.disconnect.incompatible"

  defp seen(state, id, {message, update}) do
    case ChatWindow.update(state.chat_window, update) do
      {:ok, seen, window} ->
        Valimc.Net.Link.forward_input(
          %{state | chat_window: window},
          id,
          Map.put(message, :seen, seen)
        )

      :error ->
        chat_invalid(state)
    end
  end

  defp chat_invalid(state),
    do: reject(state, Valimc.Text.message("multiplayer.disconnect.chat_validation_failed"))
end
