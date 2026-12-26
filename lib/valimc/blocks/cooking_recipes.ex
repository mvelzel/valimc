defmodule Valimc.Blocks.CookingRecipes do
  @moduledoc """
  What furnaces, smokers and blast furnaces cook, from the recipes in use
  (`Valimc.Menus.Recipes`).
  """
  alias Valimc.Data.Float32
  alias Valimc.Menus.Recipes
  alias Valimc.Protocol.{ItemStack, ItemTypes}

  @contexts Valimc.Blocks.CookingFuel.contexts()
  # What each kind of block cooks by, in the order of `CookingFuel.contexts/0`.
  @types {:smelting, :smoking, :blasting}

  @doc """
  Smelting (furnace) results by input item name (`furnace_smelt` in loot
  tables): `[name, count, patched]` of what a furnace makes of each item it
  takes, `patched` where that has components of its own (`patched/2`).
  """
  def smelting(table \\ Recipes.table()) do
    for {item, %{result: %ItemStack{} = result}} <- table.cooking.smelting,
        into: %{},
        do:
          {ItemTypes.item(item)["name"],
           [ItemTypes.item(result.item_id)["name"], result.count, patched?(result)]}
  end

  defp patched?(%ItemStack{components: components, removed: removed}),
    do: components != %{} or MapSet.size(removed) > 0

  @doc "`stack`, loot smelted from `item`, with the components its recipe gives."
  def smelted(%ItemStack{} = stack, item) do
    case Recipes.cooking(:smelting, ItemTypes.id(item)) do
      %{result: %ItemStack{} = made} ->
        components = Map.merge(made.components, stack.components)
        own = MapSet.new(Map.keys(stack.components))
        removed = made.removed |> MapSet.difference(own) |> MapSet.union(stack.removed)
        %{stack | components: components, removed: removed}

      _ ->
        stack
    end
  end

  @doc "The experience of the cooking recipe `name`, a furnace's credit; `:error` once it is gone."
  def experience(name) do
    case Recipes.get(name) do
      %{experience: experience} -> {:ok, experience}
      _ -> :error
    end
  end

  @doc "The recipe for `stack` in the furnace block `state`, with its time at the fuel's `speed`."
  def find(stack, state, speed \\ 1.0) do
    with {:ok, kind} <- Map.fetch(@contexts, state),
         true <- is_float(speed) do
      lookup(stack, elem(@types, kind), speed)
    else
      :error -> {:error, :unsupported_furnace_context}
      false -> {:error, :unsupported_cooking_speed}
    end
  end

  defp lookup(nil, _, _), do: :none

  defp lookup(%ItemStack{item_id: item} = input, type, speed) when is_integer(item) do
    _identity = ItemStack.identity_key(input)

    case Recipes.cooking(type, item) do
      nil ->
        :none

      recipe ->
        {:ok,
         %{
           key: recipe.name,
           result: recipe.result,
           experience: recipe.experience,
           base_ticks: recipe.time,
           cook_ticks: ticks(recipe.time, speed)
         }}
    end
  rescue
    _ -> {:error, :invalid_cooking_input}
  catch
    {:item_error, _} -> {:error, :invalid_cooking_input}
  end

  defp lookup(_, _, _), do: {:error, :invalid_cooking_input}

  # `getTotalCookTime`.
  defp ticks(time, speed) when speed > 0.0,
    do: ceil(Float32.round(min(Float32.round(time) / speed, 2_147_483_520.0)))

  defp ticks(time, _speed), do: time
end
