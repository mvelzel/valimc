defmodule Valimc.Blocks.Composter do
  @moduledoc """
  A composter's rules (`ComposterBlock`, VMC-043n2): its state is all there
  is of it. An item with a `minecraft:compostable` component adds a layer by
  its chance (`ComposterOracle facts`), the first one always; seven layers
  are full, and twenty ticks later (the block rules' scheduled tick) it is
  ready and gives a bone meal, which empties it.

  To hoppers, droppers and crafters it is a container (`container/1`): one
  item goes in from above while it is not full, the bone meal comes out
  below, and no other side reaches a slot. Such an entry lives for a tick:
  `steps` holds what happened to its block, oldest first, as `{from, to,
  data}` with the fill event's data (1 for a layer more) or nil where it was
  emptied.
  """
  use Valimc.Data.Facts, "registry/composter_facts.json"
  alias Valimc.Blocks.ItemNumber
  alias Valimc.Data.Blocks
  alias Valimc.Protocol.{ItemStack, ItemTypes}

  @states Blocks.states("composter")
  @levels Map.new(0..8, &{&1, Blocks.state("composter", %{"level" => "#{&1}"})})
  @level_of Map.new(@levels, fn {level, state} -> {state, level} end)
  @chances @facts["chances"]
  @by_item Map.new(@chances, fn {name, chance} -> {ItemTypes.id(name), chance} end)
  @component "minecraft:compostable"
  @full 7
  @ready 8

  @doc "Its nine states."
  def states, do: @states

  @doc "The chance in a hundred of a layer, by item name."
  def chances, do: @chances

  @doc "The level of a composter's state, nil for any other block's."
  def level(state), do: @level_of[state]

  @doc "The state of a composter at `level`."
  def state(level), do: Map.fetch!(@levels, level)

  @doc """
  The chance in a hundred that one of `stack` adds a layer, `{:layers, n}` for
  one a command gave a number of them; nil for what does not compost.
  """
  def chance(%ItemStack{item_id: item, removed: removed, components: components} = stack) do
    cond do
      MapSet.member?(removed, @component) -> nil
      not Map.has_key?(components, @component) -> @by_item[item]
      match?({:left, _}, components[@component]["layers"]) -> {:layers, layers(stack)}
      true -> layers(stack)
    end
  end

  def chance(nil), do: nil

  defp layers(stack) do
    ItemNumber.resolve(
      stack,
      @component,
      "layers",
      Map.keys(@by_item),
      &@by_item[&1],
      {:layers, 0}
    )
  end

  @doc """
  One item of `chance` put in a composter that takes one, with a `roll` of
  0..99: `{state, data}`, its state then and the fill event's data.
  """
  def fill(state, {:layers, n}, _roll) when n > 0,
    do: {state(min(level(state) + n, @full)), 1}

  def fill(state, {:layers, _}, _roll), do: {state, 0}

  def fill(state, chance, roll) do
    level = level(state)
    if level == 0 or roll < chance, do: {state(level + 1), 1}, else: {state, 0}
  end

  @doc "Whether a composter of this state takes items, and whether it is ready."
  def takes?(state), do: level(state) < @full
  def ready?(state), do: level(state) == @ready

  @doc "The bone meal it gives."
  def produce, do: ItemStack.new("minecraft:bone_meal")

  @doc "Its `WorldlyContainer` as a hopper finds it this tick."
  def container(state), do: %{kind: :composter, block: state, slots: {}, steps: []}

  @doc "A container's entry after `to` became its block."
  def step(%{block: from, steps: steps} = entry, to, data),
    do: %{entry | block: to, steps: steps ++ [{from, to, data}]}
end
