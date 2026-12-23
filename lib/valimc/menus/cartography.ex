defmodule Valimc.Menus.Cartography do
  @moduledoc """
  The cartography table's rules (VMC-051d2, `CartographyTableMenu`), pure: a
  map and paper make a larger one, a glass pane a locked one, an empty map a
  second copy. What becomes of the map itself waits until the result is taken
  (`Valimc.Menus.MapItems.taken/1`).
  """
  alias Valimc.Menus.MapItems
  alias Valimc.Protocol.{ItemStack, ItemTypes}

  @paper ItemTypes.id("paper")
  @empty_map ItemTypes.id("map")
  @glass_pane ItemTypes.id("glass_pane")

  @doc "Whether `stack` may go in the menu's slot `slot` (0 the map, 1 what is added)."
  def may_place?(0, stack), do: MapItems.id(stack) != nil
  def may_place?(1, %{item_id: item}), do: item in [@paper, @empty_map, @glass_pane]

  @doc "What the map and the addition make, or nil."
  def result(%ItemStack{} = map, %ItemStack{item_id: item}) do
    case MapItems.header(map) do
      nil ->
        nil

      %{locked: locked, scale: scale} ->
        cond do
          item == @empty_map -> %{map | count: 2}
          locked -> nil
          item == @glass_pane -> MapItems.pending(map, :lock)
          scale < 4 and MapItems.extendable?(map) -> MapItems.pending(map, :scale)
          true -> nil
        end
    end
  end

  def result(_map, _addition), do: nil
end
