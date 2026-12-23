defmodule Valimc.Player.Impulse do
  @moduledoc """
  Where a push the player gave itself began (VMC-043m5, `LivingEntity`'s
  `currentImpulse...`): a wind charge's burst or a mace's smash. The fall
  after it counts only below that height, until the player stands, swims,
  climbs or glides again once the push's grace of two seconds is over. The
  player holds it as `impulse: {y, grace}`, `y` nil when only the grace is
  left (a spear's lunge).
  """
  alias Valimc.Data.BlockFacts
  alias Valimc.World.View

  @grace 40

  @doc "The player thrown by itself from height `y` (`setIgnoreFallDamageFromCurrentImpulse`)."
  def begin(player, y), do: Map.put(player, :impulse, {y, max(grace(player), @grace)})

  @doc "After a smash: from where the last push began, if that is not above the player."
  def smashed(%{y: y} = player) do
    case player do
      %{impulse: {from, _}} when from != nil and from <= y -> begin(player, from)
      _ -> begin(player, y)
    end
  end

  @doc "`ticks` more in which nothing ends it (`applyPostImpulseGraceTime`)."
  def extend(player, ticks),
    do: Map.put(player, :impulse, {from(player), max(grace(player), ticks)})

  @doc "Another explosion hit the player: the grace is over."
  def cut(player), do: put(player, from(player), 0)

  @doc "Its end, whatever its grace (`resetCurrentImpulseContext`)."
  def clear(player), do: Map.delete(player, :impulse)

  @doc "One tick of its grace."
  def tick(%{player: %{impulse: {from, grace}} = player} = state) when grace > 0,
    do: %{state | player: put(player, from, grace - 1)}

  def tick(state), do: state

  @doc "Whether the grace lasts, in which no move is wrong (`isInPostImpulseGraceTime`)."
  def grace?(player), do: grace(player) > 0

  @doc """
  A landing after falling `distance`: what of it hurts, and the player
  (`LivingEntity.causeFallDamage`).
  """
  def landed(%{impulse: {from, _}} = player, distance) when from != nil do
    case min(distance, from - player.y) do
      left when left <= 0.0 -> {0.0, clear(player)}
      left -> {left, settle(player)}
    end
  end

  def landed(player, distance), do: {distance, player}

  @doc """
  After a move: one that stands, swims, climbs, glides or spectates has
  ended it, its grace over.
  """
  def moved(%{impulse: {from, 0}} = player) when from != nil do
    if player.motion.on_ground or Map.get(player, :in_water, false) or
         player.game_mode.current == :spectator or Valimc.Player.Gliding.gliding?(player) or
         climbs?(player),
       do: clear(player),
       else: player
  end

  def moved(player), do: player

  defp climbs?(%{x: x, y: y, z: z}) do
    case View.block(View.new(), {floor(x), floor(y), floor(z)}) do
      state when is_integer(state) -> BlockFacts.climb(state).climbable
      _ -> false
    end
  end

  # `tryResetCurrentImpulseContext`.
  defp settle(player), do: if(grace(player) == 0, do: clear(player), else: player)

  defp from(%{impulse: {from, _}}), do: from
  defp from(_player), do: nil
  defp grace(%{impulse: {_, grace}}), do: grace
  defp grace(_player), do: 0

  defp put(player, nil, 0), do: clear(player)
  defp put(player, from, grace), do: Map.put(player, :impulse, {from, grace})
end
