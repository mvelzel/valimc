defmodule Valimc.Player.Progression do
  @moduledoc "A player's durable XP; immutable award proofs stay with regions."
  alias Valimc.Data.Float32
  alias Valimc.Player.{Experience, Movement}
  alias Valimc.Protocol.Codec
  alias Valimc.World.Sounds
  defstruct experience: %Experience{}

  # A chime's rest, in ticks (`lastLevelUpTime`).
  @rest 100

  def valid?(%__MODULE__{experience: xp}), do: Experience.valid?(xp)
  def valid?(_), do: false

  @doc """
  The player `state` whose experience was `before`, with the chime of every
  fifth level for all who hear it (`Player.giveExperienceLevels`), at most
  every hundred ticks: `by` `:points` passes each level on its way, `:levels`
  only reaches the last.
  """
  def chime(state, before, by \\ :points) do
    now = state.player.progression.experience.level
    tick = state.simulation_clock.tick

    with true <- now > before.level,
         level when level != nil <- fifth(before.level, now, by),
         true <- Map.get(state, :chimed, -@rest - 1) < tick - @rest do
      volume = if level > 30, do: 1.0, else: Float32.round(level / 30)
      %{x: x, y: y, z: z} = state.player
      <<seed::signed-64>> = :crypto.strong_rand_bytes(8)

      packet =
        Sounds.packet(
          "minecraft:entity.player.levelup",
          :player,
          {x, y, z},
          seed,
          1.0,
          volume * 0.75
        )

      Movement.broadcast_player_packet(state, packet)
      Codec.send_packets(state, [packet])
      Map.put(state, :chimed, tick)
    else
      _ -> state
    end
  end

  # The first of the levels it passed that chimes.
  defp fifth(before, now, :points) do
    next = (div(before, 5) + 1) * 5
    if next <= now, do: next
  end

  defp fifth(_before, now, :levels), do: if(rem(now, 5) == 0, do: now)
end
