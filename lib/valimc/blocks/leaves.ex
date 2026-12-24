defmodule Valimc.Blocks.Leaves do
  @moduledoc """
  A leaf's distance to its log (`LeavesBlock.DISTANCE`), which no client shows.
  Vanilla's trees are generated with distances that are partly one too high, and
  every leaf of a forest corrects its own in the first ticks of its chunk.
  """
  alias Valimc.Data.Blocks

  # A leaf's state => its block and its other properties.
  @leaves for {class, ids} <- Blocks.classes(),
              String.ends_with?(class, "LeavesBlock"),
              id <- ids,
              state <- Blocks.states(Blocks.name(id)),
              into: %{},
              do: {state, {id, List.keydelete(Blocks.properties(state), "distance", 0)}}

  @keys for {id, _} <- Map.values(@leaves),
            into: %{},
            do: {Blocks.default_state(Blocks.name(id)), true}

  @doc "What a leaf's scheduled ticks are filed under, `%{key => true}`."
  def keys, do: @keys

  @doc "Whether `from` and `to` are one leaf that differs in its distance only."
  def counted?(from, to) do
    case @leaves do
      %{^from => leaf, ^to => leaf} -> true
      _ -> false
    end
  end
end
