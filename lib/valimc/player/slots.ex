defmodule Valimc.Player.Slots do
  @moduledoc """
  The slots commands reach on a player (`Player.getSlot`, VMC-053q5): the
  inventory, what is worn and held, the ender chest, the cursor and the crafting
  grid. `run/2` does a `Valimc.Menus.SlotAccess` operation in the player's
  session.
  """
  alias Valimc.Menus.{Inventory, SlotAccess, SlotRanges}
  alias Valimc.Player.{CreativeInventory, EnderChest, ItemUse}

  @menu %{offhand: 45, head: 5, chest: 6, legs: 7, feet: 8}

  @doc "`{reply, state}` of `operation`; a change shows in the open menu and to others."
  def run(state, operation) do
    {reply, next} = SlotAccess.run(operation, state, {&get/2, &put/3})

    if next.inventory == state.inventory and next.player == state.player,
      do: {reply, state},
      else: {reply, next |> CreativeInventory.resync_inventory() |> ItemUse.publish_equipment()}
  end

  defp get(state, slot) do
    case place(state, slot) do
      {:menu, menu} -> {:ok, Inventory.get(state.inventory, menu)}
      {:ender, index} -> {:ok, elem(EnderChest.slots(state.player), index)}
      :cursor -> {:ok, state.inventory.carried}
      # A player has slots for a body and a saddle, which ValiMC keeps empty.
      :unworn -> {:ok, nil}
      nil -> :none
    end
  end

  defp put(state, slot, stack) do
    case place(state, slot) do
      {:menu, menu} ->
        with true <- SlotRanges.equipment(slot) == nil or SlotAccess.wears?(slot, stack),
             {:ok, inventory} <- Inventory.creative(state.inventory, menu, stack) do
          {:ok, %{state | inventory: inventory}}
        else
          _ -> :refused
        end

      {:ender, index} ->
        slots = state.player |> EnderChest.slots() |> put_elem(index, stack)
        {:ok, %{state | player: Map.put(state.player, :ender_items, EnderChest.items(slots))}}

      :cursor ->
        {:ok, %{state | inventory: %{state.inventory | carried: stack}}}

      :unworn ->
        if stack == nil, do: {:ok, state}, else: :refused
    end
  end

  defp place(_state, slot) when slot in 0..8, do: {:menu, 36 + slot}
  defp place(_state, slot) when slot in 9..35, do: {:menu, slot}
  defp place(_state, slot) when slot in 200..226, do: {:ender, slot - 200}
  defp place(_state, 499), do: :cursor
  defp place(_state, slot) when slot in 500..503, do: {:menu, slot - 499}

  defp place(state, slot) do
    case SlotRanges.equipment(slot) do
      nil -> nil
      :mainhand -> {:menu, 36 + state.inventory.selected}
      equipment -> if menu = @menu[equipment], do: {:menu, menu}, else: :unworn
    end
  end
end
