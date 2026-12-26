defmodule Valimc.Blocks.ItemNumber do
  @moduledoc """
  A number in a component a command gave a stack (`ResolvableInt`,
  `ResolvableFloat`; VMC-060a): written out, or the name of one of the
  number providers vanilla's own items use. What such a provider gives is
  known by those items' facts. A pack's own provider counts as one that does
  not exist.
  """
  alias Valimc.Protocol.{ItemStack, ItemTypes}

  @doc """
  The number `field` of the patched `component` of `stack`. For a provider's
  name, `stock` is asked what it gives an item (by id) of `items` that names
  the same one; `default` where none does.
  """
  def resolve(%ItemStack{components: components}, component, field, items, stock, default) do
    case components[component][field] do
      {:left, number} ->
        number

      {:right, _} = named ->
        case Enum.find(items, &(stock_field(&1, component, field) == named)) do
          nil -> default
          item -> stock.(item)
        end
    end
  end

  defp stock_field(item, component, field) do
    if Map.has_key?(ItemTypes.defaults(item).values, component),
      do: ItemStack.component(%ItemStack{item_id: item}, component)[field]
  end
end
