defmodule Valimc.Blocks.Copper do
  @moduledoc """
  Copper's weathering and waxing (VMC-032c4), from `CopperOracle`'s facts
  (`priv/physics/copper.json`): each weathering block's age
  (`WeatheringCopper.WeatherState`, 0 unaffected to 3 oxidized), the block it
  weathers into (`WeatheringCopper.NEXT_BY_BLOCK`) and its waxed form
  (`HoneycombItem.WAXABLES`). A new block keeps the old state's properties
  (`Block.withPropertiesOf`).
  """
  use Valimc.Data.Facts, "physics/copper.json"
  alias Valimc.Data.Blocks

  @ages Map.new(@facts["ages"], fn [name, age] -> {Blocks.id(name), age} end)
  @next Map.new(@facts["next"], fn [from, to] -> {Blocks.id(from), to} end)
  @waxed Map.new(@facts["waxed"], fn [from, to] -> {Blocks.id(from), to} end)
  @unwaxed Map.new(@facts["waxed"], fn [from, to] -> {Blocks.id(to), from} end)

  unless map_size(@ages) == 60 and map_size(@next) == 45 and map_size(@waxed) == 60 and
           not Map.has_key?(@ages, nil),
         do: raise("Wrong copper facts")

  @doc "A weathering block's age (`ChangeOverTimeBlock.getAge`), or nil for any other state."
  def age(state), do: Map.get(@ages, Blocks.block_id(state))

  @doc "The state `state` weathers into (`WeatheringCopper.getNext`), or nil."
  def next(state), do: with_block(@next, state)

  @doc "The state honeycomb waxes `state` into (`HoneycombItem.getWaxed`), or nil."
  def waxed(state), do: with_block(@waxed, state)

  @doc "The state an axe or a join unwaxes `state` into (`HoneycombItem.WAX_OFF_BY_BLOCK`), or nil."
  def unwaxed(state), do: with_block(@unwaxed, state)

  defp with_block(map, state) do
    case Map.get(map, Blocks.block_id(state)) do
      nil -> nil
      name -> Blocks.state(name, Map.new(Blocks.properties(state)))
    end
  end
end
