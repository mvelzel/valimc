defmodule Valimc.Player.CreativeInventory do
  @moduledoc """
  The player's inventory screen (VMC-069, VMC-077i3): creative slot writes and
  drops, clicks in the inventory, its close and resynchronisation. What a
  click throws out drops at once (`Valimc.Player.Items`).
  """

  alias Valimc.Protocol.{InventoryClick, ItemStack, Packets, Wire}
  alias Valimc.Player.{Items, Menus, Statistics}

  import Valimc.Protocol.Codec, only: [send_packets: 2, reject: 2]

  alias Valimc.Player.DropThrottle
  alias Valimc.Menus.Inventory

  @doc """
  A creative slot packet, decoded by the connection (VMC-057a): the item may
  hold megabytes of data, which its group must not spend its tick reading.
  """
  def decode_slot(<<slot::signed-16, payload::binary>>),
    do: {slot, ItemStack.decode(payload, :untrusted)}

  def creative_slot(%{inventory: %{infinite_materials: false}} = state, _),
    do: resync_inventory(state)

  def creative_slot(state, payload) when is_binary(payload),
    do: creative_slot(state, decode_slot(payload))

  def creative_slot(state, {slot, item}) do
    case item do
      {:ok, stack} ->
        cond do
          slot < 0 -> creative_drop(state, stack)
          slot in 1..45 -> write_creative_slot(state, slot, stack)
          true -> resync_inventory(state)
        end

      {:unsupported, _names} ->
        send_packets(state, [
          Packets.chat("This item's components are not supported yet; slot restored")
        ])

        if slot in 1..45, do: correct_creative_slot(state, slot), else: resync_inventory(state)

      {:error, _} ->
        reject(state, "Malformed or invalid creative item")
    end
  end

  def creative_tick, do: Integer.floor_div(System.monotonic_time(:millisecond), 50)

  # Vanilla's drop throttle admits a creative drop, which conjures the stack.
  defp creative_drop(state, stack) do
    {result, input} = DropThrottle.charge(state.creative_input, creative_tick())
    state = %{state | creative_input: input}

    if result == :ok and stack != nil,
      do: Items.creative_drop(state, stack),
      else: resync_inventory(state)
  end

  def write_creative_slot(state, slot, stack, publish \\ true) do
    case Inventory.creative(state.inventory, slot, stack) do
      {:ok, inventory} ->
        if publish do
          updates = [Packets.container_slot(inventory.state_id, slot, stack)]

          updates =
            if slot in 1..4,
              do:
                updates ++
                  [
                    Packets.container_slot(
                      inventory.state_id,
                      0,
                      Inventory.crafting_result(inventory)
                    )
                  ],
              else: updates

          send_packets(state, updates)
        end

        %{state | inventory: inventory}

      {:error, _} ->
        resync_inventory(state)
    end
  end

  def correct_creative_slot(state, slot) do
    inventory = state.inventory |> Inventory.cancel_drag() |> Inventory.advance()

    send_packets(state, [
      Packets.container_slot(inventory.state_id, slot, Inventory.get(inventory, slot))
    ])

    %{state | inventory: inventory}
  end

  @doc """
  Send the open menu's whole contents again; a drag in progress ends, unless
  `drag: :keep` (the answer to a click, which may be one step of a drag).
  """
  def resync_inventory(state, opts \\ []) do
    inventory =
      if opts[:drag] == :keep, do: state.inventory, else: Inventory.cancel_drag(state.inventory)

    inventory = Inventory.advance(inventory)

    packet =
      case state.table_menu do
        %{kind: :chest, id: id, view: view} ->
          Valimc.Menus.Packets.chest_inventory(id, view.rows, view.slots, inventory)

        %{kind: :cooking, id: id, view: view} ->
          Valimc.Menus.Packets.cooking_inventory(id, view.cooking, inventory)

        %{kind: :brewing, id: id, view: view} ->
          Valimc.Menus.Packets.brewing_inventory(id, view.brewing, inventory)

        %{kind: :lectern, id: id, view: view} ->
          Valimc.Menus.Packets.lectern_inventory(id, view, inventory)

        # A hopper minecart's (VMC-046b3).
        %{kind: :vehicle, id: id, view: %{kind: :hopper} = view} ->
          Valimc.Menus.Packets.machine_inventory(id, :hopper, view.slots, inventory)

        # A horse's (VMC-046c3).
        %{kind: :vehicle, id: id, view: %{kind: :mount} = view} ->
          Valimc.Menus.Packets.mount_inventory(id, view.mount, view.slots, inventory)

        %{kind: kind, id: id, view: view} when kind in [:storage, :vehicle] ->
          Valimc.Menus.Packets.storage_inventory(id, view.kind, view.slots, inventory)

        %{kind: :crafter, id: id, view: view} ->
          Valimc.Menus.Packets.crafter_inventory(id, view, inventory)

        # The player's own ender slots (VMC-032c3).
        %{kind: :ender_chest, id: id} ->
          Valimc.Menus.Packets.storage_inventory(
            id,
            :ender_chest,
            Valimc.Player.EnderChest.slots(state.player),
            inventory
          )

        %{kind: kind, id: id, view: view} when kind in [:hopper, :dispenser] ->
          Valimc.Menus.Packets.machine_inventory(id, view.kind, view.slots, inventory)

        %{kind: :merchant, id: id} ->
          Valimc.Menus.Packets.merchant_inventory(
            id,
            inventory,
            Valimc.Player.Merchant.result(%{state | inventory: inventory})
          )

        %{kind: :beacon, id: id} ->
          Valimc.Menus.Packets.beacon_inventory(id, inventory)

        %{kind: :enchanting, id: id} ->
          Valimc.Menus.Packets.enchanting_inventory(id, inventory)

        %{kind: kind, id: id, outcome: outcome}
        when kind in [:anvil, :grindstone, :smithing, :cartography, :loom, :stonecutter] ->
          Valimc.Menus.Packets.workstation_inventory(id, inventory, outcome.result)

        %{id: id} ->
          Valimc.Menus.Packets.table_inventory(id, inventory)

        nil ->
          Valimc.Menus.Packets.inventory(inventory)
      end

    # Generic chest/table contents exclude the offhand, although native F input
    # predicts a change there. Correct its physical inventory address as well.
    offhand =
      if state.table_menu,
        do: [Packets.player_inventory_slot(40, Inventory.get(inventory, 45))],
        else: []

    properties =
      case state.table_menu do
        %{kind: :cooking, id: id, view: view} ->
          Valimc.Menus.Packets.cooking_properties(id, view.cooking)

        %{kind: :brewing, id: id, view: view} ->
          Valimc.Menus.Packets.brewing_properties(id, view.brewing)

        %{kind: :crafter, id: id, view: view, block: block} ->
          Valimc.Menus.Packets.crafter_properties(id, view, block)

        %{kind: :lectern, id: id, view: view} ->
          Valimc.Menus.Packets.lectern_properties(id, view)

        %{kind: :chest, playlist: true, id: id, view: view} ->
          Valimc.Menus.Packets.playlist_property(id, view[:playlist])

        _ ->
          []
      end

    send_packets(state, [packet, Packets.cursor(inventory.carried)] ++ offhand ++ properties)
    %{state | inventory: inventory}
  end

  def inventory_click(state, payload) do
    slots =
      case state.table_menu do
        %{kind: :chest, view: view} -> view.rows * 9 + 36
        %{kind: kind, view: view} when kind in [:storage, :vehicle] -> tuple_size(view.slots) + 36
        %{kind: :ender_chest} -> 63
        %{kind: :cooking} -> 39
        %{kind: :hopper} -> 41
        %{kind: :dispenser} -> 45
        %{kind: :merchant} -> 39
        %{kind: :lectern} -> 1
        %{kind: :beacon} -> 37
        _ -> 46
      end

    id = if state.table_menu, do: state.table_menu.id, else: 0

    case InventoryClick.decode(payload, id, slots) do
      {:ok, click} when state.table_menu != nil ->
        if click.container == state.table_menu.id,
          do: Menus.click(state, click),
          else: resync_inventory(state)

      {:ok, %{container: 0}} when state.player.game_mode.current == :spectator ->
        resync_inventory(state)

      {:ok, %{container: 0} = click} ->
        # The vanilla listener applies actions to current owner state even when
        # the reported state ID is stale. Predictions only guide replication.
        case Valimc.Menus.Click.plan(
               Valimc.Menus.Menu.inventory(),
               nil,
               state.inventory,
               click.action,
               click.slot,
               click.button
             ) do
          {:ok, nil, inventory, []} ->
            Statistics.clicked(state, click, inventory, [])

            send_packets(state, [
              Valimc.Menus.Packets.inventory(inventory),
              Packets.cursor(inventory.carried)
            ])

            Valimc.Player.RecipeBook.crafted(
              %{state | inventory: inventory},
              click,
              state.inventory,
              inventory
            )

          {:ok, nil, inventory, stacks} ->
            Menus.thrown(state, inventory, stacks, click)

          {:error, _} ->
            send_packets(state, [
              Packets.chat("This inventory operation is not supported yet; state restored")
            ])

            resync_inventory(state)
        end

      {:ok, click} ->
        send_packets(state, [Packets.packet("container_close", Wire.varint(click.container))])
        resync_inventory(state)

      {:error, _} ->
        reject(state, "Malformed inventory click")
    end
  end
end
