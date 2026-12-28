defmodule Valimc.Blocks.CookingFuel do
  @moduledoc "How long and how fast an item burns in each kind of furnace."
  alias Valimc.Blocks.{CookingBlocks, ItemNumber}
  alias Valimc.Protocol.{ItemStack, ItemTypes}
  use Valimc.Data.Facts, "physics/cooking_fuel.json"

  @kinds %{furnace: 0, smoker: 1, blast_furnace: 2}
  @contexts Map.new(CookingBlocks.states(), fn {state, kind} -> {state, @kinds[kind]} end)
  @profiles @facts["profiles"]
            |> Enum.map(fn profile ->
              profile
              |> Enum.map(fn [burn, speed] -> %{burn_ticks: burn, speed_multiplier: speed} end)
              |> List.to_tuple()
            end)
            |> List.to_tuple()
  @items List.to_tuple(@facts["items"])

  @component "minecraft:cooking_fuel"
  @fuels for {profile, item} <- Enum.with_index(Tuple.to_list(@items)), profile > 0, do: item

  @doc "The cooking blocks' states by fuel context: 0 furnace, 1 smoker, 2 blast furnace."
  def contexts, do: @contexts

  def resolve(stack, state) do
    case Map.fetch(@contexts, state) do
      {:ok, kind} -> fuel(stack, kind)
      :error -> {:error, :unsupported_furnace_context}
    end
  end

  defp fuel(nil, _), do: {:ok, %{burn_ticks: 0, speed_multiplier: 1.0}}

  defp fuel(%ItemStack{item_id: item, components: components, removed: removed} = stack, kind)
       when is_integer(item) and item > 0 and item < tuple_size(@items) do
    _identity = ItemStack.identity_key(stack)
    true = ItemTypes.item(item) != nil

    if Map.has_key?(components, @component) do
      {:ok, patched(stack, kind)}
    else
      if MapSet.member?(removed, @component),
        do: fuel(nil, kind),
        else: {:ok, elem(elem(@profiles, elem(@items, item)), kind)}
    end
  rescue
    _ -> {:error, :invalid_cooking_fuel}
  catch
    {:item_error, _} -> {:error, :invalid_cooking_fuel}
  end

  defp fuel(_, _), do: {:error, :invalid_cooking_fuel}

  # Fewer than no ticks burn as none.
  defp patched(stack, kind) do
    of = fn field, key, default ->
      stock = &Map.fetch!(elem(elem(@profiles, elem(@items, &1)), kind), key)
      ItemNumber.resolve(stack, @component, field, @fuels, stock, default)
    end

    %{
      burn_ticks: max(of.("burn_time", :burn_ticks, 0), 0),
      speed_multiplier: of.("speed_multiplier", :speed_multiplier, 1.0)
    }
  end
end
