defmodule Valimc.Session.Chat do
  @moduledoc """
  What a player says (VMC-009), in its session: its chat session, its messages and
  its commands with signed text. The connection has checked what the client saw
  (`Valimc.Session.ChatWindow`); every message then goes to each player's connection,
  which sends it in that client's terms.
  """
  require Logger
  import Valimc.Protocol.Codec, only: [reject: 2, send_packets: 2]
  alias Valimc.Commands.Source
  alias Valimc.Player.PlayerList
  alias Valimc.Protocol.{Packets, SignedChat}
  alias Valimc.Session.{ChatChain, Commands}
  alias Valimc.Text

  @doc "The client opened the chat `session` (`handleChatSessionUpdate`): every client gets its key."
  def open(state, session) do
    case ChatChain.open(state.chat_chain, session, state.player.uuid) do
      {:ok, chain} ->
        player = %{state.player | chat_session: session}
        PlayerList.update(state.connection, player)
        PlayerList.broadcast({:player_info, Valimc.Player.Packets.info_chat(player)})
        %{state | player: player, chat_chain: chain}

      :same ->
        state

      :unavailable ->
        Logger.warning("Ignoring #{state.player.name}'s chat session: Mojang's keys are missing")
        state

      {:error, key} ->
        reject(state, Text.message(key))
    end
  end

  @doc "A chat message, as `SignedChat.take_chat/1` with the signatures it covers."
  def say(%{chat_visibility: :hidden} = state, _message),
    do: tell(state, "chat.disabled.options")

  def say(state, message) do
    case ChatChain.unpack(state.chat_chain, state.player.uuid, message.signature, message) do
      {:ok, said, chain} ->
        name = Valimc.Player.Scores.name(state.player)
        spoken = {said, Text.literal(said.content)}
        PlayerList.broadcast(Valimc.Commands.Chat.event(spoken, "minecraft:chat", name))
        Valimc.Commands.Chat.log(spoken, "chat.type.text", name)
        Commands.throttle(%{state | chat_chain: chain}, :chat_throttle)

      {:error, key, chain} ->
        failed(%{state | chat_chain: chain}, key)
    end
  end

  @doc "A command without signatures; one with text to sign needs them where chat does."
  def command(state, command) do
    if SignedChat.enforced?() and Valimc.Commands.signable(command, Source.player(state)) != [],
      do: tell(state, "chat.disabled.invalid_command_signature"),
      else: Commands.command(state, command)
  end

  @doc """
  A command with the texts its player signed (`performSignedChatCommand`), as
  `SignedChat.take_command/1`. Without signatures they are the player's own, unsigned.
  """
  def signed_command(state, packet) do
    texts = Valimc.Commands.signable(packet.command, Source.player(state))

    case sign(state, packet, texts) do
      {:ok, messages, chain} ->
        Commands.command(%{state | chat_chain: chain}, {:signed, packet.command, messages})

      {:error, key, chain} ->
        failed(%{state | chat_chain: chain}, key)
    end
  end

  defp sign(state, %{signatures: []} = packet, texts),
    do: unpack(state, packet, Enum.map(texts, fn {name, text} -> {name, text, nil} end))

  defp sign(state, packet, texts) do
    texts = Map.new(Enum.reverse(texts))

    # The signatures before one of an unknown argument count.
    {known, unknown} = Enum.split_while(packet.signatures, &is_map_key(texts, elem(&1, 0)))
    signed = Enum.map(known, fn {name, signature} -> {name, texts[name], signature} end)

    with {:ok, messages, chain} <- unpack(state, packet, signed) do
      cond do
        unknown != [] ->
          {:error, "chat.disabled.invalid_command_signature", ChatChain.broken(chain)}

        map_size(messages) < map_size(texts) ->
          {:error, "chat.disabled.invalid_command_signature", chain}

        true ->
          {:ok, messages, chain}
      end
    end
  end

  defp unpack(state, packet, texts) do
    Enum.reduce_while(texts, {:ok, %{}, state.chat_chain}, fn {name, text, signature},
                                                              {:ok, messages, chain} ->
      body = Map.put(packet, :content, text)

      case ChatChain.unpack(chain, state.player.uuid, signature, body) do
        {:ok, message, chain} -> {:cont, {:ok, Map.put(messages, name, message), chain}}
        error -> {:halt, error}
      end
    end)
  end

  defp failed(state, key) do
    Logger.warning(
      "Failed to update secure chat state for #{state.player.name}: " <>
        Text.Render.string(Text.translatable(key))
    )

    tell(state, key)
  end

  defp tell(state, key) do
    message = Text.translatable(key) |> Text.color("red") |> Text.encode()
    send_packets(state, [Packets.chat(message)])
    state
  end
end
