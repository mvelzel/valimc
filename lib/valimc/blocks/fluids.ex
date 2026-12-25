defmodule Valimc.Blocks.Fluids do
  @moduledoc """
  Water and lava (VMC-031a): the settings the Rust fluid rules
  (`valimc_core::rules::fluid`) run with, and what a bucket names. The rules
  read `priv/physics/fluids.json` themselves (`FluidOracle facts`); this
  module keeps its pickup items.

  Fluid ticks are scheduled ticks keyed `{:fluid, id}` (vanilla's fluid
  registry ids: 1 flowing water, 2 water, 3 flowing lava, 4 lava).
  """
  use Valimc.Data.Facts, "physics/fluids.json"
  import Bitwise

  @pickup_items @facts["pickup_items"] |> Enum.with_index(1) |> Map.new(fn {n, i} -> {i, n} end)
  @fluids %{1 => :flowing_water, 2 => :water, 3 => :flowing_lava, 4 => :lava}
  @ids Map.new(@fluids, fn {id, name} -> {name, id} end)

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

  @doc "The id of the fluid a state holds, 0 for none (`FluidState.getType`)."
  def of(state) do
    case Valimc.Data.BlockFacts.fluid(state) do
      %{kind: :empty} -> 0
      %{kind: kind, source: true} -> @ids[kind]
      %{kind: :water} -> @ids.flowing_water
      %{kind: :lava} -> @ids.flowing_lava
    end
  end

  @doc "A fluid's id by its registry name (`minecraft:water`)."
  def id("minecraft:" <> name), do: Map.fetch!(@ids, String.to_existing_atom(name))
end
