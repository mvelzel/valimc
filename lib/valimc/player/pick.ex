defmodule Valimc.Player.Pick do
  @moduledoc """
  The pick button on an entity (`handlePickItemFromEntity`): a mob's spawn
  egg (`Mob.getPickResult`), found in the inventory or, with infinite
  materials, new (VMC-043f). Other entities and blocks give nothing yet.
  """
  alias Valimc.Entity.Creation
  alias Valimc.Menus.Inventory
  alias Valimc.Player.{Attack, CreativeInventory, ItemUse, Use}
  alias Valimc.Protocol.{ItemStack, Packets, Wire}

  import Valimc.Protocol.Codec, only: [send_packets: 2]

  # The inventory's slots in vanilla's order (hotbar, then the rest).
  @slots Enum.to_list(36..44) ++ Enum.to_list(9..35)

  def entity(state, payload) do
    {id, <<data>>} = Wire.take_varint(payload)
    true = data in 0..1

    with true <- state.life_stage == :alive,
         {:ok, %{kind: :mob, type: type}, _owner} <- Attack.target(state, id),
         %ItemStack{} = egg <- Creation.egg(type) do
      item(state, egg)
    else
      _ -> state
    end
  end

  @doc "`tryPickItem`: `stack` in the selected slot."
  def item(state, stack) do
    inventory = state.inventory

    found =
      Enum.find(@slots, &ItemStack.same_item?(Inventory.get(inventory, &1) || :none, stack))

    cond do
      found in 36..44 -> held(state, inventory, found - 36)
      found != nil -> held(state, swapped(inventory, found), hotbar(inventory))
      inventory.infinite_materials -> held(state, added(inventory, stack), hotbar(inventory))
      true -> held(state, inventory, inventory.selected)
    end
  end

  # `pickSlot`: the found stack and the hotbar slot's change places.
  defp swapped(inventory, found) do
    slot = 36 + hotbar(inventory)
    held = Inventory.get(inventory, slot)

    inventory
    |> Inventory.put(slot, Inventory.get(inventory, found))
    |> Inventory.put(found, held)
  end

  # `addAndPickItem`: what the hotbar slot held moves to a free slot, or goes.
  defp added(inventory, stack) do
    slot = 36 + hotbar(inventory)
    held = Inventory.get(inventory, slot)
    free = Enum.find(@slots, &(Inventory.get(inventory, &1) == nil))
    inventory = if held && free, do: Inventory.put(inventory, free, held), else: inventory
    Inventory.put(inventory, slot, stack)
  end

  # `getSuitableHotbarSlot`: from the selected one on, the first empty, else
  # the first not enchanted.
  defp hotbar(%{selected: selected} = inventory) do
    slots = for i <- 0..8, do: rem(selected + i, 9)

    Enum.find(slots, &(Inventory.get(inventory, 36 + &1) == nil)) ||
      Enum.find(slots, &(Attack.enchantments(Inventory.get(inventory, 36 + &1)) == %{})) ||
      selected
  end

  defp held(state, inventory, slot) do
    state =
      if match?(%Use{hand: :main}, state.active_use) and
           Inventory.held(state.inventory, :main) != Inventory.get(inventory, 36 + slot),
         do: ItemUse.stop_item_use(state),
         else: state

    changed = inventory != state.inventory
    state = %{state | inventory: %{inventory | selected: slot}}
    send_packets(state, [Packets.held_slot(slot)])
    if changed, do: CreativeInventory.resync_inventory(state), else: state
  end
end
