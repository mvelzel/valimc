defmodule Valimc.Menus.Crafting do
  @moduledoc """
  What a crafting grid of four or nine cells makes, row by row (VMC-033j):
  the first recipe of `Valimc.Menus.Recipes` that takes it, in vanilla's
  order. Results are derived, never owned inventory.
  """
  alias Valimc.Menus.Recipes
  alias Valimc.Menus.Recipes.{Assembly, Rules, Table}

  @doc "What `grid` makes by the recipes of `table`: `{:ok, stack}` or `:none`."
  def result(grid, table \\ Recipes.table()) do
    with {:ok, _name, result} <- recipe(grid, table), do: {:ok, result}
  end

  @doc "The recipe of a grid and its result: `{:ok, name, stack}` or `:none`."
  def recipe(grid, table \\ Recipes.table()) do
    with %{} = input <- Rules.input(grid),
         %{} = recipe <- Table.crafting(table, input),
         %{} = result <- Assembly.assemble(recipe, input) do
      {:ok, recipe.name, result}
    else
      nil -> :none
    end
  end

  @doc "`getRemainingItems`: what crafting from `grid` leaves of each cell, or nil."
  def remainders(grid) do
    input = Rules.input(grid)
    recipe = input && Table.crafting(Recipes.table(), input)
    Assembly.left(recipe, grid)
  end
end
