defmodule Valimc.Blocks.Fluids do
  @moduledoc """
  Water and lava (VMC-031a): the settings the Rust fluid rules
  (`valimc_core::rules::fluid`) run with, and what a bucket names. The rules
  read `priv/physics/fluids.json` themselves (`FluidOracle facts`); this
  module keeps its pickup items.

  Fluid ticks are scheduled ticks keyed `{:fluid, id}`, by the ids of vanilla's fluid
  registry: 1 water, 2 lava.
  """
  use Valimc.Data.Facts, "physics/fluids.json"
  import Bitwise
  alias Valimc.Data.BucketFacts
  alias Valimc.Protocol.ItemTypes

  @pickup_items @facts["pickup_items"] |> Enum.with_index(1) |> Map.new(fn {n, i} -> {i, n} end)
  @ids %{water: 1, lava: 2}
  @fluids Map.new(@ids, fn {name, id} -> {id, name} end)
  @names Map.new(@ids, fn {name, id} -> {"minecraft:#{name}", id} end)
  # What a bucket of each fluid, and of each mob in it, pours.
  @buckets Map.merge(
             Map.new(@ids, fn {name, id} -> {ItemTypes.id("#{name}_bucket"), id} end),
             for(
               {_, row} <- BucketFacts.types(),
               into: %{},
               do: {ItemTypes.id(row["item"]), {:mob, @names[row["content"]]}}
             )
           )

  @doc "The facts as the Rust rules parse them (read at run time)."
  def native_facts, do: Valimc.Data.Facts.read!("physics/fluids.json")

  @doc """
  The rules' settings bits (`Options::from_bits`): fast lava, and the conversion rules, that
  water and lava make sources.
  """
  def options(fast_lava, water_conversion, lava_conversion),
    do: bit(fast_lava, 1) ||| bit(water_conversion, 2) ||| bit(lava_conversion, 4)

  defp bit(true, value), do: value
  defp bit(false, _), do: 0

  @doc "The item a pickup's result (`live::Outcome::results`, item index + 1) names."
  def pickup_item(result), do: Map.fetch!(@pickup_items, result)

  @doc "A fluid id's name."
  def name(id), do: Map.fetch!(@fluids, id)

  @doc "The id of the fluid a state holds, flowing or not, 0 for none (`FluidState.getType`)."
  def of(state), do: Map.get(@ids, Valimc.Data.BlockFacts.fluid(state).kind, 0)

  @doc "The id of the fluid a state holds as a source, 0 for none (`isSourceOfType`)."
  def source(state), do: if(Valimc.Data.BlockFacts.fluid(state).source, do: of(state), else: 0)

  @doc "A fluid's id by its registry name (`minecraft:water`)."
  def id(name), do: Map.fetch!(@names, name)

  @doc """
  What the bucket `item` pours: a fluid's id, `{:mob, id}` for one with a mob in it (id nil
  where it holds no fluid), or nil for another item.
  """
  def bucket(item), do: @buckets[item]
end
