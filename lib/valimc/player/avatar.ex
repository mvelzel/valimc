defmodule Valimc.Player.Avatar do
  @moduledoc """
  What a client's settings say of its player (`ServerPlayer.updateOptions`): the skin
  layers that show, the main hand and, in the tab list, the hat. Others see them with
  the player's row (`Valimc.World.PlayerTracker`). And whether the server list may name
  it.
  """
  import Valimc.Protocol.Codec, only: [send_packets: 2]
  alias Valimc.Player.{Packets, PlayerList}

  @doc "Take `settings` (`ClientInformation`), in configuration or at the playing session."
  def take(%{player: %{skin_parts: parts, left_handed: left} = old} = state, settings) do
    player = %{
      old
      | skin_parts: settings.skin_parts,
        left_handed: settings.main_hand == 0,
        allows_listing: settings.allows_listing
    }

    if state.phase == :play and player != old, do: PlayerList.update(state.connection, player)

    if state.phase == :play and {player.skin_parts, player.left_handed} != {parts, left} do
      send_packets(state, [Packets.player_model(player)])

      if Packets.hat?(player) != Packets.hat?(old),
        do: PlayerList.broadcast({:player_info, Packets.info_hat(player)})
    end

    %{state | player: player}
  end

  # The connection of a playing session, which has no more of it than its place.
  def take(state, _settings), do: state
end
