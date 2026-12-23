defmodule Valimc.Blocks.Beacon do
  @moduledoc """
  Beacons (`BeaconBlockEntity`, VMC-045b1), pure: how many levels the pyramid
  below one has, whether its beam reaches the sky, which effects those levels
  allow and what they give the players around it. A beacon's data is its
  preserved compound (`Levels`, `primary_effect`, `secondary_effect`, a name).
  """
  alias Valimc.Data.{BlockFacts, Blocks, EffectTypes}
  alias Valimc.Protocol.Data

  @states Blocks.states("beacon")
  @bedrock Blocks.default_state("bedrock")
  @bases MapSet.new(Data.tags()["minecraft:block"]["minecraft:beacon_base_blocks"])

  # `BEACON_EFFECTS`: the effects each level adds.
  @required for {names, level} <- [
                  {~w(speed haste), 1},
                  {~w(resistance jump_boost), 2},
                  {~w(strength), 3},
                  {~w(regeneration), 4}
                ],
                name <- names,
                into: %{},
                do: {EffectTypes.id(name), level}

  @max_levels 4
  # The game ticks between two looks at the pyramid.
  @period 80

  def beacon?(state), do: state in @states
  def states, do: Enum.to_list(@states)
  def period, do: @period

  @doc "The levels and effect ids (nil for none) `compound` fields hold."
  def view(fields) do
    levels =
      case fields["Levels"] do
        {:int, levels} when levels in 0..@max_levels -> levels
        _ -> 0
      end

    %{
      levels: levels,
      primary: effect(fields["primary_effect"]),
      secondary: effect(fields["secondary_effect"])
    }
  end

  defp effect({:string, name}) do
    id = EffectTypes.id(name)
    if is_map_key(@required, id), do: id
  rescue
    _ -> nil
  end

  defp effect(_), do: nil

  @doc "`fields` with the effects chosen in the menu."
  def choose(fields, primary, secondary),
    do: fields |> store("primary_effect", primary) |> store("secondary_effect", secondary)

  defp store(fields, key, nil), do: Map.delete(fields, key)
  defp store(fields, key, id), do: Map.put(fields, key, {:string, EffectTypes.name(id)})

  @doc """
  `validateEffects`: whether a beacon of `levels` gives `primary` and
  `secondary` (effect ids or nil). The secondary is Regeneration or the
  primary again, at the fourth level.
  """
  def valid?(primary, secondary, levels) do
    first = required(primary)
    second = required(secondary)

    cond do
      secondary != nil and levels < @max_levels -> false
      first > levels or second > levels -> false
      first >= @max_levels -> false
      true -> second == 0 or second >= @max_levels or primary == secondary
    end
  end

  defp required(nil), do: 0
  # An atom is more than any level.
  defp required(id), do: Map.get(@required, id, :none)

  @doc """
  `updateBase`: the full squares of beacon base blocks below `{x, y, z}`, four
  at most, down to `min_y`; `block` reads a state. `:unknown` where a square
  has a block that cannot be read (nil) and none that ends the pyramid.
  """
  def levels({x, y, z}, min_y, block) do
    Enum.reduce_while(1..@max_levels, 0, fn step, levels ->
      if y - step < min_y do
        {:halt, levels}
      else
        cells = for dx <- -step..step, dz <- -step..step, do: {x + dx, y - step, z + dz}

        case Enum.reduce_while(cells, :full, &square(block.(&1), &2)) do
          :full -> {:cont, step}
          :broken -> {:halt, levels}
          :unknown -> {:halt, :unknown}
        end
      end
    end)
  end

  defp square(nil, _), do: {:cont, :unknown}

  defp square(state, seen) do
    if MapSet.member?(@bases, Blocks.block_id(state)), do: {:cont, seen}, else: {:halt, :broken}
  end

  @doc "Whether `states`, the column above a beacon, let its beam through."
  def clear?(states),
    do: Enum.all?(states, &(BlockFacts.dampening(&1) < 15 or &1 == @bedrock))

  @doc """
  `applyEffects`: what a beacon's `view` gives, `[{effect id, rung}]`. The
  primary is a rank higher when it was chosen twice.
  """
  def effects(%{levels: levels, primary: primary} = view) when levels > 0 and primary != nil do
    ticks = (9 + levels * 2) * 20
    top = levels >= @max_levels
    rank = if top and view.secondary == primary, do: 1, else: 0

    second =
      if top and view.secondary not in [nil, primary],
        do: [{view.secondary, {ticks, 0, true, true, true}}],
        else: []

    [{primary, {ticks, rank, true, true, true}} | second]
  end

  def effects(_view), do: []

  @doc "The box whose players a beacon of `levels` at `{x, y, z}` reaches, in a world `height` high."
  def reach({x, y, z}, levels, height) do
    r = levels * 10.0 + 10.0
    {x - r, y - r, z - r, x + 1.0 + r, y + 1.0 + r + height, z + 1.0 + r}
  end

  @doc "The box whose players see a beacon at `{x, y, z}` begin (`construct_beacon`)."
  def seen_box({x, y, z}), do: {x - 10.0, y - 9.0, z - 10.0, x + 10.0, y + 5.0, z + 10.0}
end
