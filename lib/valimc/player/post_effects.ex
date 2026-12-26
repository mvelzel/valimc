defmodule Valimc.Player.PostEffects do
  @moduledoc """
  A player's ordered list of post-effect ids (VMC-053i, `/posteffect`), sent
  whole with `post_effects` on every change. The list is saved with the player and
  cleared on respawn, as in vanilla.
  """
  alias Valimc.Data.NBT
  alias Valimc.Protocol.{Packets, Wire}
  alias Valimc.Text.Identifier

  # More than a client has; a file must not name more.
  @most 1024

  @doc "The list a player's file holds; none where one entry is no name."
  def read({:list, _} = list) do
    ids = for {:string, id} <- NBT.items(list), do: id
    if valid?(ids) and length(ids) == length(NBT.items(list)), do: ids, else: []
  end

  def read(_tag), do: []

  @doc "Whether `ids` may be a player's list."
  def valid?(ids),
    do: length(ids) <= @most and Enum.all?(ids, &(Identifier.parse(&1) == {:ok, &1}))

  @doc "What shows a player who comes into a level their list, if there is one."
  def shown(player) do
    case Map.get(player, :post_effects, []) do
      [] -> []
      ids -> [packet(ids)]
    end
  end

  def packet(ids),
    do: Packets.packet("post_effects", [Wire.varint(length(ids)), Enum.map(ids, &Wire.string/1)])

  @doc "Changes the connection's own list; returns `{changed, state}`."
  def apply(state, operation) do
    current = Map.get(state.player, :post_effects, [])

    next =
      case operation do
        {:add, id} -> if id in current, do: current, else: current ++ [id]
        {:remove, id} -> List.delete(current, id)
        :clear -> []
      end

    if next == current do
      {false, state}
    else
      player = Map.put(state.player, :post_effects, next)
      Valimc.Player.PlayerList.update(state.connection, player)
      Valimc.Protocol.Codec.send_packets(state, [packet(next)])
      {true, %{state | player: player}}
    end
  end
end
