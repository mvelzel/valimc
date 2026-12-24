defmodule Valimc.Player.Swing do
  @moduledoc """
  The arm of a player that uses something, as others see it
  (`LivingEntity.swing`, `ClientboundSwingAnimationPacket`). A use the client
  foresaw it swings for by itself; one only the server knows of
  (`InteractionResult.SUCCESS_SERVER`) it is told of too. Either starts its
  attack strength over (`ServerPlayer.swingAndResetAttackStrength`).
  """
  alias Valimc.Living.Weapons
  alias Valimc.Menus.Inventory
  alias Valimc.Player.{Attack, Movement}
  alias Valimc.Protocol.{EntityPackets, ItemStack}

  import Valimc.Protocol.Codec, only: [send_packets: 2]

  @component "minecraft:interact_animation"
  @default {:whack, 6}

  @doc "The arm of `hand` (`:main` or `:off`) swings after a use only the server knew of."
  def used(state, hand) do
    packet = packet(state, hand, interact(Inventory.held(state.inventory, hand)))
    send_packets(state, [packet])
    show(state, packet)
  end

  @doc "The same after a use the player's own client has swung for."
  def foreseen(state, hand),
    do: show(state, packet(state, hand, interact(Inventory.held(state.inventory, hand))))

  @doc "`foreseen/2` of `stack` used from `hand`, which counts (`Stats.ITEM_USED`)."
  def item(state, hand, stack) do
    Valimc.Player.Statistics.used(state, stack)
    foreseen(state, hand)
  end

  @doc "Others see the arm that throws an item away (`LivingEntity.drop`)."
  def threw(state),
    do: Movement.broadcast_player_packet(state, packet(state, :main, @default))

  @doc "The packet of the main hand's swing with `weapon` at nothing in particular (`handlePunch`)."
  def attack(state, weapon), do: packet(state, :main, Weapons.animation(weapon))

  defp packet(state, hand, {type, duration}) do
    hand = if hand == :main, do: :main_hand, else: :off_hand
    EntityPackets.swing(state.player.entity_id, hand, type, duration)
  end

  defp show(state, packet) do
    Movement.broadcast_player_packet(state, packet)

    case state do
      %{attack: %Attack{} = attack} -> %{state | attack: %{attack | ticker: 0}}
      _ -> state
    end
  end

  # `ItemStack.getInteractAnimation`.
  defp interact(nil), do: @default

  defp interact(stack) do
    case ItemStack.component(stack, @component) do
      %{"type" => type, "duration" => duration} ->
        {Valimc.Data.AiFacts.swing_type(type), duration}

      _ ->
        @default
    end
  end
end
