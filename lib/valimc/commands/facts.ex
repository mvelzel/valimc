defmodule Valimc.Commands.Facts do
  @moduledoc """
  The generated command facts (`priv/commands/facts.json`, from the pinned
  server): one decode for every reader (VMC-077o). Server version, structures,
  particle types and the item component and predicate ids.
  """
  use Valimc.Data.Facts, "commands/facts.json"
  @particles Map.new(@facts["particles"], &{&1["id"], &1})
  @structures MapSet.new(@facts["structures"])
  @item_components MapSet.new(@facts["item_components"])
  @item_predicates MapSet.new(@facts["item_predicates"])

  @contexts @facts["contexts"]

  def server_version, do: @facts["server_version"]

  @doc "What may be known in the context `name` of loot data (`ContextKeySet.allowed`)."
  def context("minecraft:" <> name), do: Map.fetch!(@contexts, name)

  def structures, do: @structures
  def particle(id), do: Map.get(@particles, id)
  def item_component?(id), do: MapSet.member?(@item_components, id)
  def item_predicate?(id), do: MapSet.member?(@item_predicates, id)
end
