defmodule Valimc.Blocks.Frogspawn do
  @moduledoc """
  Frogspawn (`FrogspawnBlock`, VMC-043k4). Placing it schedules its tick three
  to ten minutes on (the block rules' `placed`), at which it breaks without
  drops and two to five tadpoles come out in the water below; without still
  water under it, it only breaks.
  """
  use Valimc.Blocks.Behaviour
  alias Valimc.Data.{BlockFacts, Float32}

  # Half a tadpole's width, and the middle of the last place it fits.
  @near Float32.round(0.2)
  @far 0.7999999970197678

  @impl true
  def scheduled_tick({x, y, z} = position, state, read, random) do
    gone = [
      {:level_event, position, 2001, state},
      {:set, position, BlockFacts.fluid_remains(state)}
    ]

    if still_water?(read.({x, y - 1, z})) do
      gone ++
        [{:sound, position, "minecraft:block.frogspawn.hatch", 1.0, 1.0}] ++
        for _ <- 1..(2 + random.(4)), do: tadpole(position, random)
    else
      gone
    end
  end

  # `mayPlaceOn`: a water source (`#supports_frogspawn`).
  defp still_water?(nil), do: false

  defp still_water?(block),
    do: match?(%{kind: :water, source: true}, BlockFacts.fluid(block))

  defp tadpole({x, y, z}, random) do
    [east, south] = for _ <- 1..2, do: min(max(:rand.uniform_real(), @near), @far)

    {:mob, "minecraft:tadpole", {x + east, y - 0.5, z + south},
     %{yaw: 1.0 + random.(360), persistent: true}}
  end
end
