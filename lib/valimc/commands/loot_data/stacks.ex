defmodule Valimc.Commands.LootData.Stacks do
  @moduledoc """
  Stacks as item modifiers change them: components as tags, and the items that
  a component holds (`ContainerComponentManipulator`).

  An empty stack is one of air or with a count under 1; it keeps its item, as
  vanilla's does, since a later function may count it up again.
  """
  import Valimc.Commands.LootData.Fields, only: [refuse!: 1]

  alias Valimc.Data.NBT
  alias Valimc.Menus.Bundle
  alias Valimc.Protocol.{ItemData, ItemStack, ItemTypes}

  @air ItemTypes.id("minecraft:air")
  @holders ~w(minecraft:container minecraft:bundle_contents minecraft:charged_projectiles)
  @most_slots 256

  @doc "The components that hold items."
  def holders, do: @holders

  def air, do: %ItemStack{item_id: @air, count: 0}

  def empty?(nil), do: true
  def empty?(%ItemStack{item_id: @air}), do: true
  def empty?(%ItemStack{count: count}), do: count < 1

  @doc "Nil for an empty one."
  def present(stack), do: if(empty?(stack), do: nil, else: stack)

  def is?(%ItemStack{item_id: id}, name), do: id == ItemTypes.id(name)
  def name(%ItemStack{item_id: id}), do: ItemTypes.item(id)["name"]

  @doc "`ItemStack.normalize_unfinished/1`"
  def normalize(stack), do: ItemStack.normalize_unfinished(stack)

  @doc """
  `stack` once nothing more is done to it. One that no slot can hold, such as a pile of
  things that wear out, is refused: vanilla hands it out and loses it when it saves.
  """
  def finished(stack) do
    if not empty?(stack), do: ItemStack.normalize(%{stack | count: 1})
    stack
  catch
    {:item_error, reason} -> refuse!("no slot can hold what it makes (#{reason})")
  end

  @doc "The component `name` as a tag, or nil."
  def get(stack, name) do
    case ItemStack.component(stack, name) do
      value when value in [nil, :unknown] -> nil
      value -> ItemData.component_tag(name, value)
    end
  end

  @doc "`stack` with the component `name` that a tag describes, or without it for nil."
  def put(stack, name, nil) do
    normalize(%{
      stack
      | components: Map.delete(stack.components, name),
        removed: MapSet.put(stack.removed, name)
    })
  end

  def put(stack, name, tag), do: put_value(stack, name, ItemData.component_value(name, tag))

  def put_value(stack, name, value) do
    normalize(%{
      stack
      | components: Map.put(stack.components, name, value),
        removed: MapSet.delete(stack.removed, name)
    })
  end

  @doc "`ItemStack.transmuteCopy`"
  def transmute(stack, item) do
    if empty?(stack),
      do: air(),
      else: normalize(%{stack | item_id: ItemTypes.id(item)})
  end

  @doc "`limitSize`"
  def limited(stack, most \\ nil) do
    most = most || ItemStack.max_stack_size(stack)
    if empty?(stack) or stack.count <= most, do: stack, else: %{stack | count: most}
  end

  @doc "`isDamageableItem`"
  def damageable?(stack) do
    ItemStack.has_component?(stack, "minecraft:max_damage") and
      not ItemStack.has_component?(stack, "minecraft:unbreakable") and
      ItemStack.has_component?(stack, "minecraft:damage")
  end

  @doc "The items `component` holds, `air/0` for an empty slot, or nil without the component."
  def contents(stack, "minecraft:container" = component) do
    with {:list, _} = list <- get(stack, component) do
      held =
        for {:compound, %{"slot" => slot, "item" => item}} <- NBT.items(list),
            into: %{},
            do: {NBT.to_integer(slot, 32), item(item)}

      for slot <- 0..(held |> Map.keys() |> Enum.max(fn -> -1 end))//1,
          do: Map.get(held, slot, air())
    end
  end

  def contents(stack, component) do
    with {:list, _} = list <- get(stack, component),
         do: for(tag <- NBT.items(list), do: item(tag))
  end

  defp item(tag) do
    {:ok, stack} = ItemData.stack(tag)
    stack || air()
  end

  @doc "`stack` whose `component` holds `items` instead (`copyWithContents`)."
  def with_contents(stack, component, items) do
    items =
      case component do
        "minecraft:container" -> items
        "minecraft:bundle_contents" -> bundled(items)
        _ -> Enum.reject(items, &empty?/1)
      end

    keep_contents(stack, component, items)
  end

  @doc "`with_contents/3` of items that stay as they are in a bundle."
  def keep_contents(stack, "minecraft:container" = component, items) do
    entries =
      for {item, slot} <- Enum.with_index(items),
          not empty?(item),
          do: {:compound, %{"slot" => {:int, slot}, "item" => ItemData.tag(item)}}

    if length(items) > @most_slots and match?({_, [_ | _]}, Enum.split(entries, @most_slots)),
      do: throw({:refused, "a container holds at most #{@most_slots} items"})

    put(stack, component, NBT.list(entries))
  end

  def keep_contents(stack, component, items),
    do: put(stack, component, items |> Enum.map(&ItemData.tag/1) |> NBT.list())

  # Each goes into the bundle as far as it fits, the last one on top.
  defp bundled(items) do
    Enum.reduce(items, [], fn item, held ->
      if empty?(item), do: held, else: held |> Bundle.insert(item) |> elem(0)
    end)
  end
end
