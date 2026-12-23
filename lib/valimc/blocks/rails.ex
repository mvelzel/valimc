defmodule Valimc.Blocks.Rails do
  @moduledoc """
  Rails as what is put on them sees them (VMC-046b2): the block tag, and
  which states slope. Their shapes, power and floor are the block rules'
  (`valimc_core::rules::rails`).
  """
  alias Valimc.Data.Blocks
  alias Valimc.Protocol.Registries

  @rails for block <- Registries.tag("minecraft:block", "minecraft:rails"),
             state <- Blocks.states(Blocks.name(block)),
             into: %{},
             do:
               {state,
                String.starts_with?(Map.new(Blocks.properties(state))["shape"], "ascending")}

  @states Enum.sort(Map.keys(@rails))

  @doc "Every rail's state, in order."
  def states, do: @states

  def rail?(state), do: is_map_key(@rails, state)

  @doc "Whether rail `state` goes up (`RailShape.isSlope`)."
  def slope?(state), do: Map.get(@rails, state, false)
end
