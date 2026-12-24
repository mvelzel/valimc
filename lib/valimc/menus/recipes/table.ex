defmodule Valimc.Menus.Recipes.Table do
  @moduledoc """
  A set of recipes ready for use (VMC-033i): `build/1` turns parsed recipes
  into one immutable term that every menu reads (`Valimc.Menus.Recipes`).

  - `recipes`: each by its name, without its displays.
  - `displays`: a tuple of `{name, display, rest}` by the number the client
    knows it by, `rest` being what follows the display in the book's entry.
  - `book`: by name, `{numbers, notification}` of each recipe a player can know.
  """
  alias Valimc.Protocol.Wire

  @doc "The table of `recipes` (`Valimc.Menus.Recipes.Parser`), in any order."
  def build(recipes) do
    # The order vanilla registers them in: by path, then by namespace.
    recipes = Enum.sort_by(recipes, &order(&1.name))
    {displays, book} = book(recipes)

    %{
      recipes: Map.new(recipes, &{&1.name, Map.delete(&1, :displays)}),
      displays: List.to_tuple(displays),
      book: book
    }
  end

  @doc "What recipe names sort by."
  def order(name) do
    [namespace, path] = :binary.split(name, ":")
    {path, namespace}
  end

  # `RecipeManager.unpackRecipeInfo`: displays and groups count up over all.
  defp book(recipes) do
    {displays, book, _groups} =
      Enum.reduce(recipes, {[], %{}, %{}}, fn
        %{special: true}, acc ->
          acc

        recipe, {displays, book, groups} ->
          {group, groups} = group(recipe.group, groups)
          rest = IO.iodata_to_binary([group, Wire.varint(recipe.category), required(recipe)])
          first = length(displays)
          rows = for display <- recipe.displays, do: {recipe.name, display, rest}
          numbers = first..(first + length(rows) - 1)//1

          {Enum.reverse(rows, displays),
           Map.put(book, recipe.name, {numbers, recipe.notification}), groups}
      end)

    {Enum.reverse(displays), book}
  end

  # An optional number: 0, or one more than it is.
  defp group("", groups), do: {<<0>>, groups}

  defp group(name, groups) do
    groups = Map.put_new(groups, name, map_size(groups))
    {Wire.varint(groups[name] + 1), groups}
  end

  defp required(recipe) do
    ingredients = if recipe.placement, do: recipe.placement.ingredients, else: []
    [1, Wire.varint(length(ingredients)), Enum.map(ingredients, & &1.wire)]
  end
end
