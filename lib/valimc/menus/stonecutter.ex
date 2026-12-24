defmodule Valimc.Menus.Stonecutter do
  @moduledoc """
  The stonecutter's rules (VMC-034p, `StonecutterMenu`), pure: which recipes the
  stone in its slot offers, which one stays chosen, and what it cuts.

  `choice` is what the menu holds: `{index, item, recipes}`, the chosen one's
  place among those offered (-1 for none), as the client counts its buttons, and
  the item they are for. They stay as they are until another item comes, also
  when the packs change meanwhile.
  """
  alias Valimc.Menus.Recipes
  alias Valimc.Protocol.ItemStack

  @doc "The choice of a menu that has just opened."
  def fresh, do: {0, nil, []}

  @doc "`slotsChanged`: the choice once `input` is in the slot."
  def slots_changed({_, item, _} = choice, input) do
    case input && input.item_id do
      ^item -> choice
      nil -> {-1, nil, []}
      other -> {-1, other, Recipes.stonecutting(other)}
    end
  end

  @doc "`clickMenuButton`: the choice with the recipe at `button` chosen, or `:error`."
  def choose({index, item, recipes}, button) do
    if button != index and button in 0..(length(recipes) - 1)//1,
      do: {:ok, {button, item, recipes}},
      else: :error
  end

  @doc "Whether a shift click brings `stack` here (`acceptsInput`)."
  def accepts?(%ItemStack{item_id: item}), do: Recipes.stonecutting(item) != []

  @doc "The recipe chosen for `input`, or nil."
  def recipe({index, item, recipes}, %ItemStack{item_id: item}) when index >= 0,
    do: Enum.at(recipes, index)

  def recipe(_choice, _input), do: nil

  @doc "What the recipe chosen makes of `input`, or nil."
  def result(choice, input) do
    recipe = recipe(choice, input)
    recipe && recipe.result
  end

  @doc """
  What a click cut that left `left` of `input` and threw `drops`: the recipe and
  how many of its result count as crafted, or nil. Of a shift click vanilla
  counts what is left in the slot after the inventory took its share, which it
  then throws. A double click on an empty result only gathers the stone.
  """
  def cut(choice, %{slot: 1, action: action}, input, left, drops) do
    cuts = count(input) - count(left)

    case cuts > 0 && recipe(choice, input) do
      %{result: result} = recipe ->
        {recipe, if(action == :quick_move, do: total(drops), else: result.count * cuts)}

      _ ->
        nil
    end
  end

  def cut(_choice, _click, _input, _left, _drops), do: nil

  defp count(nil), do: 0
  defp count(stack), do: stack.count
  defp total(stacks), do: stacks |> Enum.map(& &1.count) |> Enum.sum()
end
