defmodule Valimc.Blocks.Rails do
  @moduledoc """
  Rails as what is put on them sees them (VMC-046b2): the block tag, and
  which states slope. Their shapes, power and floor are the block rules'
  (`valimc_core::rules::rails`).
  """
  use Valimc.Data.Tags
  alias Valimc.Data.Blocks

  # Another block a pack puts in the tag has no shape: it does not slope.
  tagged(rails(tags),
    do:
      Map.new(
        block_states(tags, "rails"),
        &{&1, String.starts_with?(Map.new(Blocks.properties(&1))["shape"] || "", "ascending")}
      )
  )

  tagged(sorted(tags), do: Enum.sort(block_states(tags, "rails")))

  @doc "Every rail's state, in order."
  def states, do: sorted()

  def rail?(state), do: is_map_key(rails(), state)

  @doc "Whether rail `state` goes up (`RailShape.isSlope`)."
  def slope?(state), do: Map.get(rails(), state, false)
end
