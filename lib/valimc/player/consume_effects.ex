defmodule Valimc.Player.ConsumeEffects do
  @moduledoc """
  What an item does to who consumed it or was saved by it (`ConsumeEffect`,
  VMC-060a): the list of a `consumable` or `death_protection` component, in
  its order. Vanilla's own foods go by `Valimc.Living.Effects`, whose
  outcome shares the meal's save.
  """
  alias Valimc.Data.EffectTypes
  alias Valimc.Player.{Eating, Movement, Vitals}
  alias Valimc.World.Sounds
  import Valimc.Protocol.Codec, only: [send_packets: 2]

  def apply(state, effects), do: Enum.reduce(effects, state, &one/2)

  defp one(%{"type" => "minecraft:clear_all_effects"}, state),
    do: remove(state, Map.keys(state.player.living.effects))

  defp one(%{"type" => "minecraft:remove_effects", "effects" => ids}, state) when is_list(ids),
    do: remove(state, Enum.map(ids, &EffectTypes.id/1))

  defp one(%{"type" => "minecraft:apply_effects", "effects" => effects} = apply, state) do
    if :rand.uniform() < Map.get(apply, "probability", 1.0) do
      Enum.reduce(effects, state, fn effect, state ->
        rung =
          {effect["duration"], effect["amplifier"], effect["ambient"], effect["show_particles"],
           effect["show_icon"]}

        change(state, EffectTypes.id(effect["id"]), [rung])
      end)
    else
      state
    end
  end

  defp one(%{"type" => "minecraft:teleport_randomly"} = effect, state),
    do: Eating.teleport(state, effect["diameter"], effect["directional_particles"])

  defp one(%{"type" => "minecraft:play_sound", "sound" => sound}, state) when is_binary(sound),
    do: sound(state, sound)

  # A tag of effects; vanilla has none.
  defp one(_effect, state), do: state

  @doc "`sound` at the player's block, which they hear too (`PlaySoundConsumeEffect`)."
  def sound(%{player: %{x: x, y: y, z: z}} = state, sound) do
    <<seed::signed-64>> = :crypto.strong_rand_bytes(8)
    at = {floor(x) + 0.5, floor(y) + 0.5, floor(z) + 0.5}
    packet = Sounds.packet(sound, :player, at, seed)
    Movement.broadcast_player_packet(state, packet)
    send_packets(state, [packet])
    state
  end

  defp remove(state, ids), do: Enum.reduce(ids, state, &change(&2, &1, :remove))

  defp change(state, id, change) do
    case Vitals.apply_effect(state, id, change) do
      {:ok, _, state} -> state
      _ -> state
    end
  end
end
