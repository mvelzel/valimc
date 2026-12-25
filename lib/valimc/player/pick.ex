defmodule Valimc.Player.Pick do
  @moduledoc """
  The pick button (`handlePickItemFromBlock`, `handlePickItemFromEntity`): a
  block's item (VMC-005d), with its data when a player with infinite materials
  asks for it, a mob's spawn egg (VMC-043f), a boat's, an end crystal's, an armour stand's,
  a painting's or an item frame's item,
  found in the inventory or, with infinite materials, new.
  """
  alias Valimc.Data.Grid
  alias Valimc.Entity.{Cart, Creation, Vehicle}
  alias Valimc.Living.Interaction
  alias Valimc.Menus.Inventory
  alias Valimc.Player.{Attack, CreativeInventory, ItemUse, Use}
  alias Valimc.Protocol.{ItemStack, Packets, Wire}
  alias Valimc.World
  alias Valimc.World.Region

  import Valimc.Protocol.Codec, only: [send_packets: 2]

  # The inventory's slots in vanilla's order (hotbar, then the rest).
  @slots Enum.to_list(36..44) ++ Enum.to_list(9..35)

  def block(state, <<position::binary-size(8), data>>) when data in 0..1 do
    {x, _, z} = position = Wire.take_position(position) |> elem(0)
    player = state.player

    with true <- state.life_stage == :alive,
         true <-
           Interaction.within_block?(
             Interaction.block_range(player),
             Interaction.eye(player),
             position
           ),
         section = Grid.section(player.dimension, Grid.chunk_key(x, z)),
         {:ok, {pid, _} = owner} when pid == self() <- World.existing_owner(section),
         data = data == 1 and state.inventory.infinite_materials,
         {:ok, %ItemStack{} = stack} <- Region.picked_block(owner, position, data) do
      item(state, stack)
    else
      _ -> state
    end
  end

  def entity(state, payload) do
    {id, <<data>>} = Wire.take_varint(payload)
    true = data in 0..1

    with true <- state.life_stage == :alive,
         {:ok, %{type: type} = view, owner} <- Attack.target(state, id),
         %ItemStack{} = stack <- result(view.kind, type) || shown(view, owner) do
      item(state, stack)
    else
      _ -> state
    end
  end

  # `getPickResult`.
  defp result(:mob, "minecraft:armor_stand"), do: ItemStack.new("armor_stand")
  defp result(:mob, type), do: Creation.egg(type)
  defp result(:object, "minecraft:end_crystal"), do: ItemStack.new("end_crystal")

  defp result(:object, type) do
    cond do
      Cart.cart?(type) -> ItemStack.new(Cart.picked(type))
      Vehicle.vehicle?(type) -> ItemStack.new(type)
      true -> nil
    end
  end

  defp result(_, _), do: nil

  # A frame's item (VMC-051c1) or a cushion's colour, which its section knows.
  defp shown(%{type: type, uuid: uuid}, owner) do
    if Valimc.Entity.Attached.attached?(type) do
      with {:ok, stack} <- Region.picked_entity(owner, uuid), do: stack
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
