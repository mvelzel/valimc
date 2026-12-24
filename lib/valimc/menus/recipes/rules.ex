defmodule Valimc.Menus.Recipes.Rules do
  @moduledoc """
  What a crafting recipe takes (`CraftingRecipe.matches`, VMC-033i, VMC-033j),
  by its kind. A grid is read through `input/1`, which leaves out its empty
  edges (`CraftingInput`). What it makes is `Valimc.Menus.Recipes.Assembly`'s.
  """
  alias Valimc.Menus.{Loom, MapItems}
  alias Valimc.Menus.Recipes.Parser
  alias Valimc.Protocol.{Books, ItemStack}

  @doc """
  `CraftingInput.of` a grid's four or nine stacks, row by row: `%{width,
  height, cells, present}`, or nil for an empty one.
  """
  def input(grid) do
    side = if match?([_, _, _, _], grid), do: 2, else: 3

    case bounds(grid, side, 0, 0, {side, -1, side, -1}, []) do
      {_, []} ->
        nil

      {{left, right, top, bottom}, present} ->
        width = right - left + 1
        height = bottom - top + 1
        whole = width == side and height == side
        cells = if whole, do: grid, else: trimmed(grid, side, 0, 0, {left, right, top, bottom})
        %{width: width, height: height, cells: cells, present: Enum.reverse(present)}
    end
  end

  # The filled columns and rows, and what fills them.
  defp bounds([], _side, _x, _y, edges, present), do: {edges, present}

  defp bounds(cells, side, side, y, edges, present),
    do: bounds(cells, side, 0, y + 1, edges, present)

  defp bounds([nil | cells], side, x, y, edges, present),
    do: bounds(cells, side, x + 1, y, edges, present)

  defp bounds([stack | cells], side, x, y, {left, right, top, _}, present) do
    edges = {min(left, x), max(right, x), min(top, y), y}
    bounds(cells, side, x + 1, y, edges, [stack | present])
  end

  defp trimmed([], _side, _x, _y, _edges), do: []
  defp trimmed(cells, side, side, y, edges), do: trimmed(cells, side, 0, y + 1, edges)

  defp trimmed([cell | cells], side, x, y, {left, right, top, bottom} = edges)
       when x >= left and x <= right and y >= top and y <= bottom,
       do: [cell | trimmed(cells, side, x + 1, y, edges)]

  defp trimmed([_ | cells], side, x, y, edges), do: trimmed(cells, side, x + 1, y, edges)

  @doc "Whether `recipe` takes `input`."
  def matches?(%{kind: :shaped} = recipe, input) do
    recipe.width == input.width and recipe.height == input.height and
      (fits?(recipe.cells, input.cells) or fits?(mirrored(recipe), input.cells))
  end

  def matches?(%{kind: :shapeless, ingredients: ingredients}, %{present: present}),
    do: length(ingredients) == length(present) and paired?(ingredients, present)

  # One target and dyes, each with its colour.
  def matches?(%{kind: :dye} = recipe, %{present: present}) do
    case Enum.split_with(present, &takes?(recipe.target, &1)) do
      {[_target], [_ | _] = dyes} -> Enum.all?(dyes, &dye?(recipe.dye, &1))
      _ -> false
    end
  end

  def matches?(%{kind: :imbue} = recipe, %{width: 3, height: 3, cells: cells}) do
    {[source], around} = cells |> Enum.with_index() |> Enum.split_with(&(elem(&1, 1) == 4))

    takes?(recipe.source, elem(source, 0)) and
      Enum.all?(around, &takes?(recipe.material, elem(&1, 0)))
  end

  def matches?(%{kind: :imbue}, _input), do: false

  def matches?(%{kind: :transmute} = recipe, %{present: present}) do
    with {[input], materials} <- Enum.split_with(present, &takes?(recipe.input, &1)),
         count = length(materials),
         true <- count in recipe.counts and Enum.all?(materials, &takes?(recipe.material, &1)) do
      size = if recipe.add, do: recipe.result.count + count, else: recipe.result.count

      # One of the same would be no recipe.
      size != 1 or
        case applied(recipe.result, 1, input) do
          nil -> false
          result -> not ItemStack.same_item?(input, result)
        end
    else
      _ -> false
    end
  end

  # A sherd or a brick in the middle of each edge.
  def matches?(%{kind: :decorated_pot} = recipe, %{width: 3, height: 3} = input) do
    length(input.present) == 4 and
      Enum.all?(Enum.with_index([recipe.back, recipe.left, recipe.right, recipe.front]), fn
        {side, index} -> takes?(side, Enum.at(input.cells, 2 * index + 1))
      end)
  end

  def matches?(%{kind: :firework_rocket} = recipe, %{present: present}) do
    counted(present, fn stack ->
      cond do
        takes?(recipe.shell, stack) -> {:shell, 1}
        takes?(recipe.fuel, stack) -> {:fuel, 3}
        takes?(recipe.star, stack) -> {:star, 9}
        true -> nil
      end
    end)
    |> has?([:shell, :fuel])
  end

  def matches?(%{kind: :firework_star} = recipe, %{present: present}) do
    counted(present, fn stack ->
      cond do
        takes?(recipe.twinkle, stack) -> {:twinkle, 1}
        takes?(recipe.trail, stack) -> {:trail, 1}
        takes?(recipe.fuel, stack) -> {:fuel, 1}
        dye?(recipe.dye, stack) -> {:dye, 9}
        shape(recipe, stack) != nil -> {:shape, 1}
        true -> nil
      end
    end)
    |> has?([:fuel, :dye])
  end

  def matches?(%{kind: :firework_star_fade} = recipe, %{present: present}) do
    counted(present, fn stack ->
      cond do
        dye?(recipe.dye, stack) -> {:dye, 9}
        takes?(recipe.target, stack) -> {:target, 1}
        true -> nil
      end
    end)
    |> has?([:dye, :target])
  end

  def matches?(%{kind: :book_cloning} = recipe, %{present: present}) do
    counted(present, fn stack ->
      cond do
        takes?(recipe.source, stack) -> if copyable?(recipe, stack), do: {:source, 1}
        takes?(recipe.material, stack) -> {:material, 9}
        true -> nil
      end
    end)
    |> has?([:source, :material])
  end

  # A map ringed by paper, not of the largest scale yet.
  def matches?(%{kind: :map_extending} = recipe, %{width: 3, height: 3, cells: cells}) do
    fits?(
      List.duplicate(recipe.material, 4) ++ [recipe.map] ++ List.duplicate(recipe.material, 4),
      cells
    ) and match?(%{scale: scale} when scale < 4, cells |> map() |> MapItems.header())
  end

  # One with patterns and one without, of one colour.
  def matches?(%{kind: :banner_duplicate} = recipe, %{present: [first, second]}) do
    banner?(recipe, first) and banner?(recipe, second) and
      Loom.banner(first) == Loom.banner(second) and
      case Enum.sort([length(Loom.layers(first)), length(Loom.layers(second))]) do
        [0, patterns] -> patterns in 1..Loom.most()
        _ -> false
      end
  end

  def matches?(%{kind: :shield_decoration} = recipe, %{present: [_, _] = present}) do
    case Enum.split_with(present, &banner?(recipe, &1)) do
      {[_banner], [target]} -> takes?(recipe.target, target) and Loom.layers(target) == []
      _ -> false
    end
  end

  # `RepairItemRecipe`: two of one item that wear out.
  def matches?(%{kind: :repair_item}, %{present: [%{item_id: item} = first, second]}) do
    second.item_id == item and
      Enum.all?([first, second], fn stack ->
        stack.count == 1 and ItemStack.has_component?(stack, "minecraft:max_damage") and
          ItemStack.has_component?(stack, "minecraft:damage")
      end)
  end

  def matches?(_recipe, _input), do: false

  @doc "The shape that `stack` gives a firework star, or nil."
  def shape(recipe, stack),
    do:
      Enum.find_value(recipe.shapes, fn {shape, items} -> if takes?(items, stack), do: shape end)

  @doc "Whether `stack` is a banner that `recipe` takes."
  def banner?(recipe, stack), do: takes?(recipe.banner, stack) and Loom.banner(stack) != nil

  @doc "The first of `stacks` that is of a map, or nil."
  def map(stacks), do: Enum.find(stacks, &(&1 && MapItems.id(&1) != nil))

  defp copyable?(recipe, stack) do
    case Books.content(stack) do
      %{"generation" => generation} -> generation in recipe.generations
      nil -> false
    end
  end

  # How many of `stacks` play each part, or nil once one plays none or a part
  # has more than its most: `part` gives `{part, most}` or nil.
  defp counted(stacks, part) do
    Enum.reduce_while(stacks, %{}, fn stack, counts ->
      with {name, most} <- part.(stack),
           count = Map.get(counts, name, 0) + 1,
           true <- count <= most do
        {:cont, Map.put(counts, name, count)}
      else
        _ -> {:halt, nil}
      end
    end)
  end

  defp has?(counts, parts), do: counts != nil and Enum.all?(parts, &is_map_key(counts, &1))

  @doc """
  `ItemStackTemplate.apply`: `count` of the template's item (`stack`'s for one
  that names none) with `stack`'s own components under the template's, or nil
  for what no stack can be.
  """
  def applied(template, count, stack) do
    Parser.stack(%ItemStack{
      item_id: template.item_id || stack.item_id,
      count: count,
      components:
        stack.components
        |> Map.drop(MapSet.to_list(template.removed))
        |> Map.merge(template.components),
      removed:
        stack.removed
        |> MapSet.union(template.removed)
        |> MapSet.difference(MapSet.new(Map.keys(template.components)))
    })
  end

  @doc "Whether an ingredient takes `stack`; nil takes an empty cell."
  def takes?(nil, stack), do: stack == nil
  def takes?(_ingredient, nil), do: false
  def takes?(%{items: items}, stack), do: MapSet.member?(items, stack.item_id)

  defp dye?(ingredient, stack),
    do: takes?(ingredient, stack) and ItemStack.has_component?(stack, "minecraft:dye")

  defp fits?([ingredient | cells], [stack | stacks]),
    do: takes?(ingredient, stack) and fits?(cells, stacks)

  defp fits?([], []), do: true

  defp mirrored(recipe),
    do: recipe.cells |> Enum.chunk_every(recipe.width) |> Enum.flat_map(&Enum.reverse/1)

  # Whether each ingredient can have a stack of its own: an augmenting path for
  # each in turn.
  defp paired?([ingredient], [stack]), do: takes?(ingredient, stack)

  defp paired?(ingredients, stacks) do
    choices =
      for ingredient <- ingredients do
        for {stack, index} <- Enum.with_index(stacks), takes?(ingredient, stack), do: index
      end

    [] not in choices and
      choices
      |> Enum.with_index()
      |> Enum.reduce_while(%{}, fn {_, ingredient}, taken ->
        case pair(ingredient, List.to_tuple(choices), taken, MapSet.new()) do
          {:ok, taken} -> {:cont, taken}
          {:no, _seen} -> {:halt, nil}
        end
      end) != nil
  end

  defp pair(ingredient, choices, taken, seen) do
    Enum.reduce_while(elem(choices, ingredient), {:no, seen}, fn stack, {:no, seen} ->
      if MapSet.member?(seen, stack) do
        {:cont, {:no, seen}}
      else
        seen = MapSet.put(seen, stack)

        with %{^stack => holder} <- taken,
             {:no, seen} <- pair(holder, choices, taken, seen) do
          {:cont, {:no, seen}}
        else
          {:ok, taken} -> {:halt, {:ok, Map.put(taken, stack, ingredient)}}
          %{} -> {:halt, {:ok, Map.put(taken, stack, ingredient)}}
        end
      end
    end)
  end
end
