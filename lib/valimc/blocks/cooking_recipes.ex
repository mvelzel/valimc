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
  tables): `[name, count]` of what a furnace makes of each item it takes.
  """
  def smelting(table \\ Recipes.table()) do
    for {item, %{result: %ItemStack{} = result}} <- table.cooking.smelting,
        into: %{},
        do: {ItemTypes.item(item)["name"], [ItemTypes.item(result.item_id)["name"], result.count]}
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
         true <- speed in [0.0, 1.0, 2.0] do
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
    do: ceil(Float32.round(Float32.round(time) / speed))

  defp ticks(time, _speed), do: time
end
