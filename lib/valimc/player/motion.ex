defmodule Valimc.Player.Motion do
  @moduledoc "Player-owned accepted movement observations; ground flags are client reports."
  alias Valimc.Data.Float32
  import Bitwise

  defstruct fall_distance: 0.0,
            velocity: {0.0, 0.0, 0.0},
            physical_ground: false,
            settled: false,
            swimming: false,
            # Moves since the last tick, `{from, to, axis}` (at most 100, VMC-077l2).
            paths: [],
            stuck_multiplier: {0.0, 0.0, 0.0},
            known_movement: {0.0, 0.0, 0.0},
            on_ground: false,
            horizontal_collision: false,
            received: false,
            # How far it has walked and its next step's distance, whether the
            # server has it on the ground and on what (`Entity.move`, VMC-042d).
            stride: {0.0, 1.0, false, nil},
            # Whether the server has it touching water; nil before its first tick.
            wet: nil

  def valid_distance?(distance),
    do: is_float(distance) and distance >= 0.0 and distance <= 60_000_000.0

  def distance(player), do: Map.get(player, :motion, %__MODULE__{}).fall_distance

  @doc "Native fall accumulation, before upward-motion or flight resets."
  def fall_step(distance, dy, ground, water)
      when is_number(distance) and distance >= 0 and distance <= 60_000_000 and
             is_number(dy) and abs(dy) <= 60_000_000 and is_boolean(ground) and
             is_boolean(water) do
    # Native fallDistance is double, but each downward delta is cast to float.
    rounded = Float32.round(dy)
    distance = if dy < 0 and not water, do: distance - rounded, else: distance * 1.0
    landed = if ground and distance > 0, do: distance
    {if(ground, do: 0.0, else: distance), landed}
  end

  def accept(%__MODULE__{} = motion, {dx, dy, dz} = movement, flags, flying)
      when is_number(dx) and is_number(dy) and is_number(dz) and is_integer(flags) and
             flags in 0..255 and is_boolean(flying) do
    ground = (flags &&& 1) != 0
    {distance, _landed} = fall_step(motion.fall_distance, dy, ground, false)

    %{
      motion
      | fall_distance: if(flying or dy > 0, do: 0.0, else: distance),
        known_movement: movement,
        on_ground: ground,
        horizontal_collision: (flags &&& 2) != 0,
        received: true
    }
  end

  @doc "After a move by something else, a lid or a piston."
  def moved(%__MODULE__{stride: stride} = motion, velocity, ground),
    do: %{motion | velocity: velocity, on_ground: ground, stride: put_elem(stride, 2, ground)}

  def finish_tick(%__MODULE__{received: true} = motion), do: %{motion | received: false}

  def finish_tick(%__MODULE__{} = motion),
    do: %{motion | known_movement: {0.0, 0.0, 0.0}}

  def flight(%__MODULE__{} = motion, true), do: %{motion | fall_distance: 0.0, swimming: false}
  def flight(%__MODULE__{} = motion, false), do: motion

  @doc "`checkFallDistanceAccumulation`: something holds up the fall (VMC-045d)."
  def cushioned(%__MODULE__{fall_distance: distance} = motion),
    do: %{motion | fall_distance: min(distance, 1.0)}

  # A correction puts the player back where the server had it: the moves the
  # client made since are not the player's.
  def corrected(%__MODULE__{} = motion),
    do: %{motion | known_movement: {0.0, 0.0, 0.0}, received: false, paths: []}
end
