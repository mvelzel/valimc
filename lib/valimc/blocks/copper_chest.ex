defmodule Valimc.Blocks.CopperChest do
  @moduledoc """
  A weathering copper chest (`WeatheringCopperChestBlock`, VMC-032c4): a
  chest (`Valimc.Blocks.Chest`) that weathers on a random tick
  (`ChangeOverTimeBlock.changeOverTime`) unless it is a double chest's right
  half or anyone has it open. One tick in about eighteen
  (`0.05688889`) tries: copper of a lower age within Manhattan distance 4
  stops it; otherwise it weathers with chance `((older + 1) / (older + same
  + 1))²`, times 0.75 while unaffected. The right half follows its left
  half's block by its shape update (`CopperChestBlock.updateShape`), and the
  entry stays with both.
  """
  use Valimc.Blocks.Behaviour
  alias Valimc.Blocks.{Chest, Copper}
  alias Valimc.Data.Float32

  @gate Float32.round(0.05688889)
  @unaffected Float32.round(0.75)
  @bits 16_777_216
  @cells for x <- -4..4,
             y <- -4..4,
             z <- -4..4,
             (abs(x) + abs(y) + abs(z)) in 1..4,
             do: {x, y, z}

  @impl true
  def block_entity(state), do: Chest.block_entity(state)

  @doc """
  The random tick: `{:set, position, next}` when the chest weathers.
  `context.viewed?` says whether anyone has the chest at a position open.
  """
  @impl true
  def random_tick(position, state, read, random, context) do
    with true <- Chest.part(state) != "right",
         false <- context.viewed?.(position),
         true <- next_float(random) < @gate,
         next when next != nil <- next_state(position, state, read, random) do
      [{:set, position, next}]
    else
      _ -> []
    end
  end

  @impl true
  def random_tick(position, state, read, random),
    do: random_tick(position, state, read, random, %{viewed?: fn _ -> false end})

  # `ChangeOverTimeBlock.getNextState`: nil when copper of a lower age is
  # near, or the chance draw fails (an oxidized chest draws, then has no next).
  defp next_state({x, y, z}, state, read, random) do
    own = Copper.age(state)

    counts =
      Enum.reduce_while(@cells, {0, 0}, fn {dx, dy, dz}, {older, same} ->
        case age_at(read, {x + dx, y + dy, z + dz}) do
          age when is_integer(age) and age < own -> {:halt, nil}
          age when is_integer(age) and age > own -> {:cont, {older + 1, same}}
          ^own -> {:cont, {older, same + 1}}
          nil -> {:cont, {older, same}}
        end
      end)

    with {older, same} <- counts do
      chance = Float32.round((older + 1) / (older + same + 1))
      modifier = if own == 0, do: @unaffected, else: 1.0
      actual = Float32.round(Float32.round(chance * chance) * modifier)
      if next_float(random) < actual, do: Copper.next(state)
    end
  end

  # Blocks outside the region read as nothing.
  defp age_at(read, position) do
    case read.(position) do
      nil -> nil
      block -> Copper.age(block)
    end
  end

  # `RandomSource.nextFloat`: 24 random bits.
  defp next_float(random), do: random.(@bits) / @bits
end
