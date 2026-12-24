defmodule Valimc.Menus.Recipes.Rules do
  @moduledoc """
  What a crafting recipe takes and makes (`CraftingRecipe.matches` and
  `assemble`, VMC-033i), by its kind. A grid is read through `input/1`, which
  leaves out its empty edges (`CraftingInput`).
  """
  alias Valimc.Menus.Recipes.Parser
  alias Valimc.Protocol.ItemStack

  @doc """
  `CraftingInput.of` a grid's four or nine stacks, row by row: `%{width,
  height, cells, present}`, or nil for an empty one.
  """
  def input(grid) do
    side = if length(grid) == 4, do: 2, else: 3

    filled =
      for {stack, index} <- Enum.with_index(grid),
          stack != nil,
          do: {rem(index, side), div(index, side), stack}

    if filled != [] do
      {left, right} = filled |> Enum.map(&elem(&1, 0)) |> Enum.min_max()
      {top, bottom} = filled |> Enum.map(&elem(&1, 1)) |> Enum.min_max()
      at = Map.new(filled, fn {x, y, stack} -> {{x, y}, stack} end)

      %{
        width: right - left + 1,
        height: bottom - top + 1,
        cells: for(y <- top..bottom, x <- left..right, do: at[{x, y}]),
        present: Enum.map(filled, &elem(&1, 2))
      }
    end
  end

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

  def matches?(_recipe, _input), do: false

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
