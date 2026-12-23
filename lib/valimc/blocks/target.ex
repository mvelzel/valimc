defmodule Valimc.Blocks.Target do
  @moduledoc """
  A target block's strength (`TargetBlock.getRedstoneStrength`): 15 at the
  centre of the face a projectile hit, 1 at its edge.
  """

  @doc "The strength of a hit at `at` on `face` (0 down to 5 east)."
  def strength({x, y, z}, face) do
    distance =
      case div(face, 2) do
        0 -> max(off(x), off(z))
        1 -> max(off(x), off(y))
        2 -> max(off(y), off(z))
      end

    max(1, ceil(15.0 * min(max((0.5 - distance) / 0.5, 0.0), 1.0)))
  end

  defp off(value), do: abs(value - Float.floor(value * 1.0) - 0.5)
end
