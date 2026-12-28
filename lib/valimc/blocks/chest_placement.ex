defmodule Valimc.Blocks.ChestPlacement do
  @moduledoc """
  A chest's heading from a yaw, and the cells it could join. Placement itself uses
  the shared generated rules.
  """
  import Bitwise

  # The native floor-to-int saturates before its low two bits choose a direction.
  # Reducing an unbounded float angle modulo360 first gives different huge-yaw results.
  def horizontal(yaw) when is_number(yaw) and abs(yaw) <= 3.4028234663852886e38 do
    quarter = yaw / 90.0 + 0.5
    index = quarter |> floor() |> max(-2_147_483_648) |> min(2_147_483_647) |> band(3)
    {:ok, elem({3, 4, 2, 5}, index)}
  end

  def horizontal(_), do: {:error, :invalid_chest_yaw}

  def neighbors({x, y, z}), do: [{x - 1, y, z}, {x + 1, y, z}, {x, y, z - 1}, {x, y, z + 1}]
end
