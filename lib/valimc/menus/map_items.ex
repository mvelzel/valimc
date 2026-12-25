defmodule Valimc.Menus.MapItems do
  @moduledoc """
  What crafting and the cartography table do with maps (VMC-051d): a stack
  says which map it is (`minecraft:map_id`), and one made larger or locked
  becomes a new map when it is taken (`MapItem.onCraftedPostProcess`).

  The maps themselves belong to the world, above this context: it installs
  the module that answers for them (`install!/1`).
  """
  use Valimc.Data.Tags
  alias Valimc.Protocol.ItemStack

  @doc "What the map `id` is (`dimension`, `x`, `z`, `scale`, `locked`), or nil."
  @callback header(id :: integer) :: map | nil
  @doc "A new map one scale up from the map `id`: its id, nil without one."
  @callback scale(id :: integer) :: integer | nil
  @doc "A new map that is a locked copy of the map `id`: its id, nil without one."
  @callback lock(id :: integer) :: integer | nil

  @id "minecraft:map_id"
  @pending "minecraft:map_post_processing"
  tagged(clonable(tags), do: MapSet.new(ids(tags, "item", "clonable_maps")))
  tagged(extendable(tags), do: MapSet.new(ids(tags, "item", "extendable_maps")))

  def install!(module), do: :persistent_term.put(__MODULE__, module)

  @doc "Whether copies of the stack can be made."
  def clonable?(%ItemStack{item_id: id}), do: MapSet.member?(clonable(), id)
  def clonable?(_), do: false

  @doc "Whether the stack is of an item whose map can be made larger."
  def extendable?(%ItemStack{item_id: id}), do: MapSet.member?(extendable(), id)
  def extendable?(_), do: false

  @doc "The id of the stack's map, or nil."
  def id(%ItemStack{} = stack), do: ItemStack.component(stack, @id)
  def id(_), do: nil

  @doc "What the stack's map is, or nil for a stack without one."
  def header(stack), do: with(id when id != nil <- id(stack), do: maps().header(id))

  @doc "One of `stack` that becomes a larger (`:scale`) or locked (`:lock`) map when taken."
  def pending(stack, change), do: put(%{stack | count: 1}, @pending, Atom.to_string(change))

  @doc "The stack as it is once taken out of a result slot."
  def taken(%ItemStack{components: %{@pending => change} = components} = stack) do
    # Paper with a map's id keeps the mark: only a map (`MapItem`) heeds it.
    if clonable?(stack),
      do: finish(%{stack | components: Map.delete(components, @pending)}, change),
      else: stack
  end

  def taken(stack), do: stack

  defp finish(stack, change) do
    with old when old != nil <- id(stack),
         new when new != nil <- change(change, old) do
      put(stack, @id, new)
    else
      nil -> stack
    end
  end

  defp change("scale", id), do: maps().scale(id)
  defp change("lock", id), do: maps().lock(id)

  defp put(stack, name, value),
    do: %{
      stack
      | components: Map.put(stack.components, name, value),
        removed: MapSet.delete(stack.removed, name)
    }

  defp maps, do: :persistent_term.get(__MODULE__)
end
