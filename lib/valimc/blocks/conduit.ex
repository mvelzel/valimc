defmodule Valimc.Blocks.Conduit do
  @moduledoc """
  Conduits (`ConduitBlockEntity`, VMC-045d), pure: the frame around one, how
  far it reaches, the effect it gives and the box it looks for a target in.
  """
  alias Valimc.Data.{BlockFacts, Blocks, EffectTypes}
  alias Valimc.Protocol.Data

  @states Blocks.states("conduit")
  @frame MapSet.new(Data.tags()["minecraft:block"]["minecraft:conduit_effect_block"])
  @active 16
  @hunts 42
  @hunt_range 8
  @power {:add, EffectTypes.id("conduit_power"), [{260, 0, true, true, true}]}

  @water for x <- -1..1, y <- -1..1, z <- -1..1, do: {x, y, z}
  # Three rings of five by five, one across each axis.
  @rings for x <- -2..2,
             y <- -2..2,
             z <- -2..2,
             {ax, ay, az} = {abs(x), abs(y), abs(z)},
             ax > 1 or ay > 1 or az > 1,
             (x == 0 and (ay == 2 or az == 2)) or (y == 0 and (ax == 2 or az == 2)) or
               (z == 0 and (ax == 2 or ay == 2)),
             do: {x, y, z}

  def conduit?(state), do: state in @states
  def states, do: Enum.to_list(@states)

  @doc """
  `updateShape`: how many blocks the frame around `position` has, 0 without
  water in all 27 cells; `block` reads a state. `:unknown` where a cell that
  matters cannot be read (nil).
  """
  def frame({x, y, z}, block) do
    read = fn {dx, dy, dz} -> block.({x + dx, y + dy, z + dz}) end

    case Enum.reduce_while(@water, :wet, &wet(read.(&1), &2)) do
      :wet -> Enum.reduce_while(@rings, 0, &count(read.(&1), &2))
      :dry -> 0
      :unknown -> :unknown
    end
  end

  defp wet(nil, _), do: {:cont, :unknown}

  defp wet(state, seen),
    do: if(BlockFacts.fluid(state).kind == :water, do: {:cont, seen}, else: {:halt, :dry})

  defp count(nil, _), do: {:halt, :unknown}

  defp count(state, count),
    do: {:cont, if(MapSet.member?(@frame, Blocks.block_id(state)), do: count + 1, else: count)}

  @doc "Whether a conduit with a frame of `size` works, and whether it hunts."
  def active?(size), do: size >= @active
  def hunts?(size), do: size >= @hunts

  @doc "What it gives a player it reaches, in water or rain."
  def power, do: @power

  @doc "Whether a conduit with a frame of `size` reaches a player at `{x, y, z}`."
  def reaches?(position, size, {x, y, z}),
    do: near?(position, {floor(x), floor(y), floor(z)}, div(size, 7) * 16)

  @doc "The box a new target is in."
  def hunting_box({x, y, z}) do
    r = @hunt_range
    {x - r * 1.0, y - r * 1.0, z - r * 1.0, x + 1.0 + r, y + 1.0 + r, z + 1.0 + r}
  end

  @doc "Whether the target it has, at `{x, y, z}`, stays one."
  def holds?(position, {x, y, z}),
    do: near?(position, {floor(x), floor(y), floor(z)}, @hunt_range)

  # `Vec3i.closerThan`.
  defp near?({x, y, z}, {px, py, pz}, range) do
    {dx, dy, dz} = {px - x, py - y, pz - z}
    dx * dx + dy * dy + dz * dz < range * range
  end
end
