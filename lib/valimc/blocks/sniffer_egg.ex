defmodule Valimc.Blocks.SnifferEgg do
  @moduledoc """
  Sniffer eggs (`SnifferEggBlock`, VMC-043l1): placed, one cracks twice and
  hatches a snifflet at its centre, a third of 24,000 ticks apart, or of
  12,000 on what boosts it (moss). Placing one, and each crack, schedules the
  next tick: the block rules do that (`wild_placed`), as vanilla's `onPlace`.
  """
  use Valimc.Blocks.Behaviour
  alias Valimc.Data.{BlockFacts, Blocks, Float32}

  @baby_age -48_000

  @impl true
  def scheduled_tick({x, y, z} = position, state, _read, _random) do
    case Map.new(Blocks.properties(state))["hatch"] do
      "2" ->
        [
          {:sound, position, "minecraft:block.sniffer_egg.hatch", 0.7, pitch()},
          {:level_event, position, 2001, state},
          {:game_event, :block_destroy, position, state},
          {:set, position, BlockFacts.fluid_remains(state)},
          {:mob, "minecraft:sniffer", {x + 0.5, y + 0.5, z + 0.5},
           %{data: %{age: @baby_age}, yaw: yaw()}}
        ]

      hatch ->
        cracked = Blocks.state("sniffer_egg", %{"hatch" => "#{String.to_integer(hatch) + 1}"})

        [
          {:sound, position, "minecraft:block.sniffer_egg.crack", 0.7, pitch()},
          {:set, position, cracked},
          {:game_event, :block_place, position, cracked}
        ]
    end
  end

  defp pitch do
    roll = Float32.round(:rand.uniform_real())
    Float32.round(Float32.round(0.9) + Float32.round(roll * Float32.round(0.2)))
  end

  # `Mth.wrapDegrees` of a turn of the level's random.
  defp yaw do
    degrees = Float32.round(Float32.round(:rand.uniform_real()) * 360.0)
    if degrees >= 180.0, do: degrees - 360.0, else: degrees
  end
end
