defmodule Valimc.Player.Lodged do
  @moduledoc """
  The arrows and bee stingers stuck in a player (VMC-097a), which its own
  client and those that see it draw (`LivingEntity.getArrowCount`,
  `getStingerCount`). `player.lodged` counts each kind with the ticks until one
  falls out, sooner the more there are. A respawned player has none, and
  neither is saved.
  """
  alias Valimc.Player.{Packets, PlayerList}
  import Valimc.Protocol.Codec, only: [send_packets: 2]

  @doc "How many arrows and how many stingers are in `player`."
  def counts(player) do
    lodged = Map.get(player, :lodged, %{})
    {count(lodged, :arrow), count(lodged, :stinger)}
  end

  defp count(lodged, kind), do: lodged |> Map.get(kind, {0, 0}) |> elem(0)

  @doc "One more of `kind` (`:arrow` or `:stinger`) after a hit that took."
  def stick(state, kind) do
    lodged = Map.get(state.player, :lodged, %{})
    {count, left} = Map.get(lodged, kind, {0, 0})
    changed(state, Map.put(lodged, kind, {count + 1, left}))
  end

  @doc "`LivingEntity.tick`: one falls out every `30 - count` seconds."
  def tick(%{player: %{lodged: lodged}} = state) when lodged != %{} do
    next =
      for {kind, {count, left}} <- lodged, stay = pull(count, left), into: %{}, do: {kind, stay}

    if Enum.all?(lodged, fn {kind, {count, _}} -> count(next, kind) == count end),
      do: %{state | player: %{state.player | lodged: next}},
      else: changed(state, next)
  end

  def tick(state), do: state

  defp pull(count, left) do
    case if(left <= 0, do: 20 * (30 - count), else: left) - 1 do
      left when left > 0 -> {count, left}
      left when count > 1 -> {count - 1, left}
      _ -> nil
    end
  end

  defp changed(state, lodged) do
    player = Map.put(state.player, :lodged, lodged)
    PlayerList.update(state.connection, player)
    send_packets(state, [Packets.player_lodged(player)])
    %{state | player: player}
  end
end
