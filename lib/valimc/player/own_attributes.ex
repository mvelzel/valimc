defmodule Valimc.Player.OwnAttributes do
  @moduledoc """
  `/attribute` on a player (VMC-053q6): its base values and modifiers, kept in
  its living state, and what its equipment, effects, sprint and game mode add.
  Only what the server and the client both act on can be changed.
  """
  alias Valimc.Living.{Armor, Attributes, Enchant, OwnAttributes, Weapons}
  alias Valimc.Data.{EffectTypes, HostileFacts}
  alias Valimc.Player.{Enchantments, PlayerList, Vitals}
  alias Valimc.Protocol.ItemStack

  # `Player.createAttributes`.
  @known MapSet.new(Weapons.player_attributes())
  @settable Enum.map(
              ~w(attack_damage attack_knockback attack_speed camera_distance
                 entity_interaction_range fall_damage_multiplier knockback_resistance luck
                 max_health movement_speed safe_fall_distance),
              &("minecraft:" <> &1)
            )

  @doc "`{answer, state}`, the answers of `Region.attribute/4`."
  def run(state, name, op) do
    player = state.player
    known = name in @known

    result =
      known &&
        OwnAttributes.run(player.living.attributes, name, op, base(name), derived(state, name))

    case result do
      false ->
        {{:error, :no_attribute}, state}

      {:changed, _own} when name not in @settable ->
        {{:error, :unsupported}, state}

      {:changed, own} ->
        player = %{player | living: %{player.living | attributes: own}}
        PlayerList.update(state.connection, player)
        {{:ok, nil}, publish(%{state | player: player}, name)}

      answer ->
        {answer, state}
    end
  end

  defp base(name), do: Weapons.player_base(name)

  defp publish(state, "minecraft:entity_interaction_range") do
    Valimc.Protocol.Codec.send_packets(state, [
      Valimc.Living.Packets.interaction_attributes(state.player)
    ])

    state
  end

  defp publish(state, _name), do: Vitals.publish_effect_attributes(state)

  # The modifiers vanilla keeps on the attribute itself.
  defp derived(%{player: player} = state, name) do
    equipment = Armor.equipment(state.inventory)

    worn =
      for {slot, %ItemStack{} = stack} <- equipment,
          {^name, id, amount, op} <-
            Weapons.modifiers(stack, slot) ++ Enchant.modifiers(Enchant.levels(stack), slot),
          do: {id, amount, op}

    effects =
      for {effect, [{_, amplifier, _, _, _} | _]} <- player.living.effects,
          {^name, id, amount, op} <-
            HostileFacts.effect_modifiers(EffectTypes.name(effect), amplifier),
          do: {id, amount, op}

    worn ++ effects ++ Enchantments.location_modifiers(state, name) ++ mode(player, name)
  end

  defp mode(player, "minecraft:movement_speed") do
    sprint =
      if Attributes.sprinting?(player.input.shared_flags), do: [Attributes.sprint()], else: []

    sprint ++ Valimc.Player.Movement.frost(player)
  end

  defp mode(%{game_mode: %{current: :creative}}, "minecraft:entity_interaction_range"),
    do: [{"minecraft:creative_mode_entity_range", 2.0, 0}]

  defp mode(%{game_mode: %{current: :creative}}, "minecraft:block_interaction_range"),
    do: [{"minecraft:creative_mode_block_range", 0.5, 0}]

  defp mode(_player, _name), do: []
end
