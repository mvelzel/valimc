defmodule Valimc.Player.Presence do
  @moduledoc """
  Joining and leaving (VMC-010f): vanilla's server log lines and the yellow
  "joined the game" and "left the game" messages every player sees.

  `PlayerList.placeNewPlayer` logs `Name[/address:port] logged in with entity id
  N at (x, y, z)` and broadcasts `multiplayer.player.joined`;
  `ServerGamePacketListenerImpl.onDisconnect` logs `Name lost connection:
  reason` and broadcasts `multiplayer.player.left`. A connection records its
  disconnect reason (`Valimc.Protocol.Codec.record_reason/1`) where it ends the session; a closed socket is
  vanilla's "End of stream".
  """
  require Logger
  alias Valimc.Text
  alias Valimc.Text.Render
  alias Valimc.Protocol.Packets

  def joined(state) do
    player = state.player
    [x, y, z] = Enum.map([player.x, player.y, player.z], &Valimc.Text.Number.java(&1 * 1.0, 64))

    Logger.info(
      "#{player.name}[#{address(state.socket)}] logged in with entity id #{player.entity_id} at (#{x}, #{y}, #{z})"
    )

    message =
      if String.downcase(player.name) == String.downcase(player.former_name),
        do: Text.translatable("multiplayer.player.joined", [name(player)]),
        else:
          Text.translatable("multiplayer.player.joined.renamed", [
            name(player),
            player.former_name
          ])

    message = Text.color(message, "yellow")

    Logger.info(Render.string(message))
    Valimc.Protocol.Codec.send_packets(state, [Packets.chat(Text.encode(message))])
    Valimc.Player.PlayerList.broadcast({:chat, Text.encode(message)}, state.connection)
    state
  end

  def left(%{phase: :play, player: %{name: _} = player}, exit_reason) do
    reason =
      case {Valimc.Protocol.Codec.reason(), exit_reason} do
        {nil, :shutdown} -> Text.translatable("multiplayer.disconnect.server_shutdown")
        {nil, {:shutdown, _}} -> Text.translatable("multiplayer.disconnect.server_shutdown")
        {nil, _} -> Text.translatable("disconnect.endOfStream")
        {%Valimc.Protocol.ServerText{tag: tag}, _} -> tag
        {text, _} when is_binary(text) -> Text.literal(text)
        {_, _} -> Text.translatable("disconnect.endOfStream")
      end

    Logger.info("#{player.name} lost connection: #{Render.string(reason)}")
    message = Text.translatable("multiplayer.player.left", [name(player)]) |> Text.color("yellow")
    Logger.info(Render.string(message))
    Valimc.Player.PlayerList.broadcast({:chat, Text.encode(message)}, self())
  end

  def left(_state, _exit_reason), do: :ok

  defp name(player), do: Valimc.Player.Scores.name(player)

  defp address(socket) when is_port(socket) do
    case Valimc.config(:log_ips) && :inet.peername(socket) do
      false -> "IP hidden"
      {:ok, {{a, b, c, d}, port}} -> "/#{a}.#{b}.#{c}.#{d}:#{port}"
      _ -> "local"
    end
  end

  defp address(_socket), do: "local"
end
