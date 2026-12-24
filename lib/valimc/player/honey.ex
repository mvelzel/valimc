defmodule Valimc.Player.Honey do
  @moduledoc """
  What a honey block does beside slowing the player (VMC-043j3,
  `HoneyBlock`): its sound and particles where the player lands on it or
  slides down its side, and the advancement for sliding. The kernel slows
  the fall (`contacts::slid`) and says which block did it. The player's own
  client plays the sound itself.
  """
  alias Valimc.Player.{Advancements, Hand, Movement}
  alias Valimc.Protocol.EntityPackets

  import Valimc.Protocol.Codec, only: [send_packets: 2]

  @honey Valimc.Data.Blocks.default_state("honey_block")
  @slide "minecraft:block.honey_block.slide"

  @doc "A server tick whose kinetics `tick` slid the player down a honey block."
  def slide(%{simulation_due: true} = state, %{honey: {_, _, _}}) do
    if rem(Valimc.World.GameTick.current(), 20) == 0,
      do: Advancements.trigger(state.player.uuid, :slide_down_block, %{blocks: @honey})

    if :rand.uniform(5) == 1, do: Hand.sound(state, @slide, :player, false)
    if :rand.uniform(5) == 1, do: event(state, 53)
    state
  end

  def slide(state, _tick), do: state

  @doc "After a move that landed on `{state, distance, cell}` (or nil)."
  def land(state, {@honey, _distance, _cell}) do
    Hand.sound(state, @slide, :player, false)
    event(state, 54)
    state
  end

  def land(state, _landed), do: state

  defp event(state, event) do
    packet = EntityPackets.entity_event(state.player.entity_id, event)
    send_packets(state, [packet])
    Movement.broadcast_player_packet(state, packet)
  end
end
