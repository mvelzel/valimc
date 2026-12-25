defmodule Valimc.Player.Wearing do
  @moduledoc """
  Armour and other equipment put on from the hand (VMC-005e,
  `Equippable.swapWithEquipmentSlot`), and the sound a piece makes when it
  is put on by any means (`LivingEntity.onEquipItem`).
  """
  alias Valimc.Menus.Inventory
  alias Valimc.Player.{CreativeInventory, Hand, Items, ItemUse}
  alias Valimc.Protocol.{ItemStack, Registries}

  @component "minecraft:equippable"
  # The menu's slots by equipment slot, and the peers' (`Equipment`) by it.
  @slots %{"head" => 5, "chest" => 6, "legs" => 7, "feet" => 8, "offhand" => 45}
  @worn %{"head" => 5, "chest" => 4, "legs" => 3, "feet" => 2, "offhand" => 1}

  @doc "The equippable component a use puts `stack` on by, or nil."
  def swaps(nil), do: nil

  def swaps(%ItemStack{} = stack) do
    case ItemStack.component(stack, @component) do
      %{"swappable" => true, "slot" => slot} = equippable when is_map_key(@slots, slot) ->
        if allowed?(equippable["allowed_entities"]), do: equippable

      _ ->
        nil
    end
  end

  @doc "The equipment slot a dispenser puts `stack` in on a player, or nil (`canEquipWithDispenser`)."
  def dispensable(%ItemStack{} = stack) do
    case ItemStack.component(stack, @component) do
      %{"dispensable" => true, "slot" => slot} = equippable when is_map_key(@slots, slot) ->
        if allowed?(equippable["allowed_entities"]), do: String.to_existing_atom(slot)

      _ ->
        nil
    end
  end

  @doc "A dispenser's `stack` goes on the player; one that found its place taken drops at them."
  def dress(state, stack) do
    slot = @slots[Atom.to_string(dispensable(stack))]
    inventory = state.inventory

    state =
      with nil <- Inventory.get(inventory, slot) do
        %{state | inventory: inventory |> Inventory.put(slot, stack) |> Inventory.advance()}
      else
        _ ->
          with(
            :error <- Items.drop(state, inventory, [stack]),
            do: state,
            else: ({:ok, state} -> state)
          )
      end

    state |> CreativeInventory.resync_inventory() |> ItemUse.publish_equipment()
  end

  defp allowed?(nil), do: true

  defp allowed?({:tag, tag}),
    do: Valimc.Data.EntityTypes.id("player") in Registries.members("minecraft:entity_type", tag)

  defp allowed?(types), do: "minecraft:player" in types

  @doc """
  Swap the stack in `hand` with what its slot holds: nothing where that is
  the same item or a cursed piece holds on (a creative player takes it off).
  A stack of several gives one and what was worn goes to the inventory.
  """
  def swap(state, hand, stack, equippable) do
    inventory = state.inventory
    slot = @slots[equippable["slot"]]
    worn = Inventory.get(inventory, slot)
    creative = state.player.game_mode.current == :creative

    if (worn != nil and ItemStack.same_item?(stack, worn)) or
         (worn != nil and not creative and bound?(worn)) do
      CreativeInventory.resync_inventory(state)
    else
      state = Valimc.Player.Swing.item(state, hand, stack)
      held = if hand == :main, do: 36 + inventory.selected, else: 45

      {to_hand, back} =
        cond do
          stack.count > 1 and inventory.infinite_materials -> {stack, worn}
          stack.count > 1 -> {%{stack | count: stack.count - 1}, worn}
          worn != nil -> {worn, nil}
          creative -> {stack, nil}
          true -> {nil, nil}
        end

      inventory =
        inventory
        |> Inventory.cancel_drag()
        |> Inventory.put(held, to_hand)
        |> Inventory.put(slot, %{stack | count: 1})
        |> Inventory.advance()

      {inventory, rest} =
        if back, do: Inventory.return_stack(inventory, back), else: {inventory, nil}

      state =
        with %{count: count} when count > 0 <- rest,
             {:ok, state} <- Items.drop(state, inventory, [rest]) do
          state
        else
          _ -> %{state | inventory: inventory}
        end

      state |> CreativeInventory.resync_inventory() |> ItemUse.publish_equipment()
    end
  end

  defp bound?(worn),
    do: Valimc.Living.Enchant.prevents_armor_change?(Valimc.Living.Enchant.levels(worn))

  @doc """
  The sounds of the pieces that `now` has on and `before` had not, heard by
  the player too. Wear alone is no new piece, but one swapped for a more
  worn one is.
  """
  def sounds(state, before, now) do
    for {name, slot} <- @worn,
        piece = now[slot],
        piece != nil and piece != before[slot] and not worn_down?(state, before[slot], piece),
        %{"slot" => ^name, "equip_sound" => sound} when is_binary(sound) <-
          [ItemStack.component(piece, @component)],
        do: Hand.sound(state, sound, :player, true)

    :ok
  end

  defp worn_down?(_state, nil, _piece), do: false

  defp worn_down?(state, before, piece),
    do:
      ItemStack.same_item?(undamaged(before), undamaged(piece)) and
        not taken_off?(state, before)

  # The piece worn before is now in the inventory or on the cursor.
  defp taken_off?(%{inventory: now, equipment_source: {_, slots}}, piece),
    do: Enum.count([now.carried | Map.values(now.slots)], &(&1 == piece)) >= held(slots, piece)

  defp held(slots, piece), do: Enum.count(slots, fn {_, stack} -> stack == piece end)

  defp undamaged(stack),
    do: %{stack | components: Map.delete(stack.components, "minecraft:damage")}
end
