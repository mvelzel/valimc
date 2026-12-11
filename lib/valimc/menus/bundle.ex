defmodule Valimc.Menus.Bundle do
  @moduledoc """
  A bundle's contents (VMC-004b9, `BundleContents` and its `Mutable`): the
  held stacks in order, newest first, and their weight, a fraction of one
  that the contents may not pass. An item weighs one over its max stack
  size; a bundle one sixteenth plus its own contents; a beehive with bees
  one. Inserting merges into an equal stack, which moves to the front;
  removing takes the selected stack, or the first. Pure: the click engine
  (`Valimc.Menus.Click`) applies it to the clicked or carried bundle.
  """
  alias Valimc.Protocol.ItemStack

  @component "minecraft:bundle_contents"

  @doc "Whether `stack` is a bundle (`BundleItem`: its own click behaviour)."
  def bundle?(%ItemStack{item_id: id}),
    do: Valimc.Protocol.ItemTypes.item(id)["inventory_click_override"] == true

  def bundle?(_), do: false

  @doc "A bundle's contents, newest first (its `bundle_contents`); nil without the component."
  def contents(%ItemStack{} = stack), do: ItemStack.component(stack, @component)

  @doc "`stack` holding `contents`."
  def put_contents(%ItemStack{} = stack, contents),
    do:
      ItemStack.normalize(%{stack | components: Map.put(stack.components, @component, contents)})

  @doc "The contents' weight as `{numerator, denominator}`, or `:error` past what vanilla adds up."
  def weight(contents) do
    Enum.reduce_while(contents, {0, 1}, fn stack, total ->
      case item_weight(stack) do
        :error -> {:halt, :error}
        weight -> {:cont, add(total, times(weight, stack.count))}
      end
    end)
  end

  # `BundleContents.getWeight`.
  defp item_weight(stack) do
    cond do
      ItemStack.has_component?(stack, @component) ->
        case weight(contents(stack) || []) do
          :error -> :error
          inner -> add(inner, {1, 16})
        end

      (ItemStack.component(stack, "minecraft:bees") || []) != [] ->
        {1, 1}

      true ->
        {1, ItemStack.max_stack_size(stack)}
    end
  end

  @doc "Whether `stack` may go in a bundle (`canItemBeInBundle`: anything but a shulker box)."
  def fits?(nil), do: false
  def fits?(stack), do: not Valimc.Blocks.ShulkerBox.item?(stack)

  @doc """
  How many of `stack` fit in `contents` (`getMaxAmountToAdd`), 0 when it may
  not go in at all.
  """
  def room(contents, stack) do
    with true <- fits?(stack),
         {n, d} <- weight(contents),
         {wn, wd} <- item_weight(stack) do
      # floor((1 - n/d) / (wn/wd)), at least 0.
      max(Integer.floor_div((d - n) * wd, d * wn), 0)
    else
      _ -> 0
    end
  end

  @doc """
  `Mutable.tryInsert`: `{contents, inserted}`; the inserted part merges into
  an equal stack, which moves to the front, or goes in front itself.
  """
  def insert(contents, nil), do: {contents, 0}

  def insert(contents, stack) do
    case min(stack.count, room(contents, stack)) do
      0 ->
        {contents, 0}

      amount ->
        held = ItemStack.normalize(%{stack | count: amount})

        index =
          if ItemStack.max_stack_size(stack) > 1,
            do: Enum.find_index(contents, &ItemStack.same_item?(&1, held))

        case index do
          nil ->
            {[held | contents], amount}

          i ->
            {merged, rest} = List.pop_at(contents, i)
            {[%{merged | count: merged.count + amount} | rest], amount}
        end
    end
  end

  @doc """
  `Mutable.removeOne`: `{contents, removed}`, taking the stack at `selected`
  when it is one, else the first; nil when empty.
  """
  def remove_one([], _selected), do: {[], nil}

  def remove_one(contents, selected) do
    index =
      if is_integer(selected) and selected in 0..(length(contents) - 1), do: selected, else: 0

    {removed, rest} = List.pop_at(contents, index)
    {rest, removed}
  end

  @doc """
  `Mutable.toggleSelectedItem`: the new selection from the current one and
  the requested index (-1 clears it).
  """
  def toggle(contents, current, index) do
    if current != index and is_integer(index) and index in 0..(length(contents) - 1)//1,
      do: index,
      else: -1
  end

  defp add({a, b}, {c, d}), do: reduce(a * d + c * b, b * d)
  defp times({a, b}, n), do: reduce(a * n, b)

  defp reduce(n, d) do
    g = Integer.gcd(n, d)
    if g > 1, do: {div(n, g), div(d, g)}, else: {n, d}
  end
end
