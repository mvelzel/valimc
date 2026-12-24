defmodule Valimc.Menus.RecipePlacement do
  @moduledoc """
  A click on a recipe in the book (`ServerPlaceRecipe`, VMC-033i): its
  ingredients move from the player's inventory into the grid, one of each, one
  more of each when they are there already, or as many as go with `all`. What
  the grid held goes back first.

  A plan is pure and whole: it gives the new grid and inventory together, or
  says that nothing happens.
  """
  alias Valimc.Menus.Inventory
  alias Valimc.Menus.Recipes.Rules
  alias Valimc.Protocol.ItemStack

  # The slots a recipe takes from, in the order vanilla looks through them.
  @storage Enum.to_list(36..44) ++ Enum.to_list(9..35)

  # What a player's inventory may take (`Valimc.Menus.Inventory`).
  @max_bytes 1_048_576

  @grids %{
    inventory: %{side: 2, grid: [1, 2, 3, 4], clear: [1, 2, 3, 4]},
    table: %{
      side: 3,
      grid: Enum.map(0..8, &{:table, &1}),
      clear: Enum.map(0..8, &{:table, &1})
    },
    # A furnace gives its result back as well, and its fuel counts as an item.
    cooking: %{side: 1, grid: [{:container, 0}], clear: [{:container, 0}, {:container, 2}]}
  }

  @doc """
  Places `recipe` in the `menu` (`:inventory`, `:table` or `:cooking`, whose
  three slots are `slots`):

  - `{:placed, slots, inventory, drops}`;
  - `{:ghost, slots, inventory, drops}`: the items lack; the grid is cleared;
  - `:unchanged`.

  With `drop` (creative) what no longer fits the inventory is thrown out;
  without it the grid must fit first. `order`, a list of item ids, is the order
  items are tried in; by default that of the inventory and then the grid.
  """
  def plan(menu, slots, inventory, recipe, all, drop, order \\ nil) do
    layout = Map.fetch!(@grids, menu)
    held = {slots, inventory}

    cond do
      recipe.placement == nil ->
        :unchanged

      not drop and not room?(held, layout) ->
        :unchanged

      true ->
        amounts = amounts(menu, held, layout)
        order = order || order(menu, held, layout)
        items = Enum.filter(order, &wanted?(recipe.placement.ingredients, amounts, &1))

        if pick(recipe.placement.ingredients, items, amounts, 1),
          do: place(menu, layout, held, recipe, all, items, amounts),
          else: finish(:ghost, clear(held, layout))
    end
  end

  defp finish(kind, {{slots, inventory}, drops}) do
    if Inventory.encoded_size(inventory) <= @max_bytes do
      inventory = inventory |> Inventory.cancel_drag() |> Inventory.advance()
      {kind, slots, inventory, Enum.reverse(drops)}
    else
      :unchanged
    end
  end

  defp place(menu, layout, held, recipe, all, items, amounts) do
    ingredients = recipe.placement.ingredients
    placed = for address <- layout.grid, stack = get(held, address), do: stack
    matches = matches?(menu, recipe, Enum.map(layout.grid, &get(held, &1)))
    most = most(ingredients, items, amounts)

    if matches and Enum.any?(placed, &(min(most, ItemStack.max_stack_size(&1)) <= &1.count)) do
      :unchanged
    else
      count =
        cond do
          all -> most
          matches -> (placed |> Enum.map(& &1.count) |> Enum.min()) + 1
          true -> 1
        end

      with used when used != nil <- pick(ingredients, items, amounts, count),
           limit = used |> Enum.map(&stock_limit/1) |> Enum.min() |> min(count),
           used when used != nil <-
             if(limit == count, do: used, else: pick(ingredients, items, amounts, limit)) do
        {held, drops} = clear(held, layout)

        held =
          layout.side
          |> cells(recipe)
          |> Enum.reduce(held, fn {ingredient, index}, held ->
            fill(held, Enum.at(layout.grid, index), Enum.at(used, ingredient), limit)
          end)

        finish(:placed, {held, drops})
      else
        nil -> :unchanged
      end
    end
  end

  defp matches?(:cooking, recipe, [stack]),
    do: stack != nil and Rules.takes?(recipe.input, stack)

  defp matches?(_menu, recipe, grid) do
    case Rules.input(grid) do
      nil -> false
      input -> Rules.matches?(recipe, input)
    end
  end

  defp stock_limit(item), do: ItemStack.max_stack_size(%ItemStack{item_id: item})

  # ## The grid

  defp get({slots, _inventory}, {:container, index}), do: elem(slots, index)
  defp get({_slots, inventory}, address), do: Inventory.get(inventory, address)

  defp put({slots, inventory}, {:container, index}, stack),
    do: {put_elem(slots, index, stack), inventory}

  defp put({slots, inventory}, address, stack),
    do: {slots, Inventory.put(inventory, address, stack)}

  defp clear(held, layout) do
    Enum.reduce(layout.clear, {held, []}, fn address, {held, drops} ->
      {slots, inventory} = put(held, address, nil)
      {inventory, left} = Inventory.return_stack(inventory, get(held, address))
      {{slots, inventory}, if(left, do: [left | drops], else: drops)}
    end)
  end

  # `testClearGrid`, with its rough edges: a stack with any room for some of it
  # counts as fitting, and the others share free slots by item alone.
  defp room?({_slots, inventory} = held, layout) do
    free = Enum.count(@storage, &(Inventory.get(inventory, &1) == nil))

    layout.grid
    |> Enum.map(&get(held, &1))
    |> Enum.reject(&(&1 == nil or partly_fits?(inventory, &1)))
    |> Enum.reduce_while([], fn stack, waiting ->
      joined =
        Enum.find_index(
          waiting,
          &(&1.item_id == stack.item_id and &1.count != ItemStack.max_stack_size(&1) and
              &1.count + stack.count <= ItemStack.max_stack_size(&1))
        )

      cond do
        joined != nil ->
          {:cont, List.update_at(waiting, joined, &%{&1 | count: &1.count + stack.count})}

        length(waiting) >= free ->
          {:halt, :full}

        true ->
          {:cont, waiting ++ [stack]}
      end
    end) != :full
  end

  defp partly_fits?(inventory, stack) do
    Enum.any?([45 | @storage], fn slot ->
      present = Inventory.get(inventory, slot)

      present != nil and present.count < ItemStack.max_stack_size(present) and
        ItemStack.same_item?(present, stack)
    end)
  end

  @doc """
  `PlaceRecipeHelper`: the cells of a grid `side` wide that `recipe` fills,
  `{ingredient, cell}` each. A narrow or low shape goes in the middle.
  """
  def cells(side, recipe) do
    {width, height} =
      if recipe.kind == :shaped, do: {recipe.width, recipe.height}, else: {side, side}

    left = middle(width, side)
    top = middle(height, side)
    width = min(width, side)

    for {ingredient, index} <- Enum.with_index(recipe.placement.slots),
        ingredient != nil,
        y = top + div(index, width),
        y < side,
        do: {ingredient, y * side + left + rem(index, width)}
  end

  defp middle(size, side), do: if(size * 2 < side, do: div(side - size, 2), else: 0)

  # Fills one cell from the first slots that hold the plain item.
  defp fill(held, _address, _item, 0), do: held

  defp fill({_slots, inventory} = held, address, item, count) do
    present = get(held, address)

    case Enum.find(@storage, &source?(Inventory.get(inventory, &1), item, present)) do
      nil ->
        held

      slot ->
        stack = Inventory.get(inventory, slot)
        taken = min(count, stack.count)
        left = if stack.count > taken, do: %{stack | count: stack.count - taken}
        filled = %{stack | count: taken + if(present, do: present.count, else: 0)}

        held |> put(slot, left) |> put(address, filled) |> fill(address, item, count - taken)
    end
  end

  defp source?(nil, _item, _present), do: false

  defp source?(stack, item, present),
    do:
      stack.item_id == item and plain?(stack) and
        (present == nil or ItemStack.same_item?(present, stack))

  @doc "`Inventory.isUsableForCrafting`: not damaged, enchanted or named."
  def plain?(%ItemStack{components: components}) when map_size(components) == 0, do: true

  def plain?(%ItemStack{} = stack) do
    damaged =
      ItemStack.has_component?(stack, "minecraft:max_damage") and
        not ItemStack.has_component?(stack, "minecraft:unbreakable") and
        (ItemStack.component(stack, "minecraft:damage") || 0) > 0 and
        ItemStack.component(stack, "minecraft:max_damage") > 0

    not damaged and (ItemStack.component(stack, "minecraft:enchantments") || %{}) == %{} and
      not ItemStack.has_component?(stack, "minecraft:custom_name")
  end

  # ## Which items go where (`StackedContents`)

  # What the inventory and the grid hold of each item, a stack counting for no
  # more than its own limit.
  defp amounts(menu, held, layout) do
    for {_address, stack} <- counted(menu, held, layout), reduce: %{} do
      amounts ->
        count = min(stack.count, ItemStack.max_stack_size(stack))
        Map.update(amounts, stack.item_id, count, &(&1 + count))
    end
  end

  defp order(menu, held, layout),
    do: menu |> counted(held, layout) |> Enum.map(&elem(&1, 1).item_id) |> Enum.uniq()

  defp counted(menu, held, layout) do
    storage = for slot <- @storage, stack = get(held, slot), plain?(stack), do: {slot, stack}
    grid = if menu == :cooking, do: Enum.map(0..2, &{:container, &1}), else: layout.grid

    storage ++
      for address <- grid,
          stack = get(held, address),
          menu == :cooking or plain?(stack),
          do: {address, stack}
  end

  defp wanted?(ingredients, amounts, item),
    do:
      Map.get(amounts, item, 0) > 0 and
        Enum.any?(ingredients, &MapSet.member?(&1.items, item))

  # `tryPickAll`: how often the recipe can be made at once.
  defp most(ingredients, items, amounts) do
    ingredients
    |> Enum.map(fn ingredient ->
      items
      |> Enum.filter(&MapSet.member?(ingredient.items, &1))
      |> Enum.map(&amounts[&1])
      |> Enum.max(fn -> 0 end)
    end)
    |> Enum.min()
    |> then(&search(0, &1 + 1, ingredients, items, amounts))
  end

  # `least` can be made, `most` cannot.
  defp search(least, most, _ingredients, _items, _amounts) when most - least <= 1, do: least

  defp search(least, most, ingredients, items, amounts) do
    middle = div(least + most, 2)

    if pick(ingredients, items, amounts, middle),
      do: search(middle, most, ingredients, items, amounts),
      else: search(least, middle, ingredients, items, amounts)
  end

  # `RecipePicker.tryPick`: the item each ingredient takes `count` of, or nil.
  # Items go to ingredients one at a time in the order of `items`, each along a
  # path that may move ones given before.
  defp pick(ingredients, items, amounts, count) do
    ingredients = ingredients |> Enum.with_index() |> Enum.map(fn {i, at} -> {at, i.items} end)

    with %{} = given <- assign(ingredients, items, amounts, count, %{}),
         do: for({at, _} <- ingredients, do: given[at])
  end

  defp assign(ingredients, _items, _amounts, _count, given)
       when map_size(given) == length(ingredients),
       do: given

  defp assign(ingredients, items, amounts, count, given) do
    found =
      Enum.reduce_while(items, MapSet.new(), fn item, seen ->
        if amounts[item] >= count do
          case path(item, ingredients, given, MapSet.put(seen, {:item, item})) do
            {:ok, given} -> {:halt, {item, given}}
            {:no, seen} -> {:cont, seen}
          end
        else
          {:cont, seen}
        end
      end)

    case found do
      {item, given} ->
        assign(ingredients, items, Map.update!(amounts, item, &(&1 - count)), count, given)

      %MapSet{} ->
        nil
    end
  end

  # A free ingredient for `item`, or one whose item finds another.
  defp path(item, ingredients, given, seen) do
    Enum.reduce_while(ingredients, {:no, seen}, fn {at, accepted}, {:no, seen} ->
      holder = Map.get(given, at)

      cond do
        MapSet.member?(seen, at) or holder == item or not MapSet.member?(accepted, item) ->
          {:cont, {:no, seen}}

        holder == nil ->
          {:halt, {:ok, Map.put(given, at, item)}}

        MapSet.member?(seen, {:item, holder}) ->
          {:cont, {:no, MapSet.put(seen, at)}}

        true ->
          seen = seen |> MapSet.put(at) |> MapSet.put({:item, holder})

          case path(holder, ingredients, given, seen) do
            {:ok, given} -> {:halt, {:ok, Map.put(given, at, item)}}
            no -> {:cont, no}
          end
      end
    end)
  end
end
