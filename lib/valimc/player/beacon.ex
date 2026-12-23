defmodule Valimc.Player.Beacon do
  @moduledoc """
  A player's beacon menu (VMC-045b1, `BeaconMenu`), in the session the group
  hosts. Its one slot is the player's menu input (`Inventory.payments`), which
  is thrown out, never given back, when the menu closes. The levels and
  effects the client shows are the block's, read each tick; the effects it
  sends (`set_beacon`) are the section's to allow, and cost the payment.
  """
  alias Valimc.Blocks.Beacon
  alias Valimc.Data.NBT
  alias Valimc.Menus.{Click, Inventory, Menu}
  alias Valimc.Menus.Packets, as: MenuPackets
  alias Valimc.Player.{Items, ItemUse, Mining, Statistics}
  alias Valimc.Protocol.{Packets, Wire}
  alias Valimc.World.Region

  import Valimc.Protocol.Codec, only: [send_packets: 2, reject: 2]

  @block Valimc.Data.Blocks.default_state("beacon")

  @doc "Open the beacon at `position` (its section's owner `owner`)."
  def open(state, position, owner, sequence) do
    id = rem(state.table_counter, 127) + 1

    inventory =
      state.inventory
      |> Inventory.cancel_drag()
      |> Map.update!(:payments, &(&1 || {nil}))
      |> Inventory.advance()

    state = state |> ItemUse.stop_item_use() |> Mining.cancel_mining()
    fields = fields(owner, position) || %{}

    menu = %{
      kind: :beacon,
      id: id,
      position: position,
      owner: owner,
      block: @block,
      view: Beacon.view(fields)
    }

    state = %{state | inventory: inventory, table_menu: menu, table_counter: id}

    send_packets(
      state,
      [
        Packets.ack(sequence),
        MenuPackets.open_beacon(id, fields["CustomName"]),
        MenuPackets.beacon_inventory(id, inventory),
        Packets.cursor(inventory.carried)
      ] ++ MenuPackets.beacon_properties(id, menu.view)
    )

    state
  end

  @doc "A click in the menu."
  def click(state, click) do
    case Click.plan(Menu.beacon(), nil, state.inventory, click.action, click.slot, click.button) do
      {:ok, nil, inventory, drops} ->
        case Items.drop(state, inventory, drops) do
          {:ok, state} ->
            Statistics.threw(state, drops)
            sync(state)

          :error ->
            sync(state)
        end

      {:error, _} ->
        sync(state)
    end
  end

  defp sync(state) do
    inventory = Inventory.advance(state.inventory)

    send_packets(state, [
      MenuPackets.beacon_inventory(state.table_menu.id, inventory),
      Packets.cursor(inventory.carried)
    ])

    %{state | inventory: inventory}
  end

  @doc "The menu's data slots follow the block (`broadcastChanges`), once a tick."
  def check(%{table_menu: %{view: view} = menu} = state) do
    case fields(menu.owner, menu.position) do
      nil ->
        state

      fields ->
        next = Beacon.view(fields)

        if next == view do
          state
        else
          changed =
            Enum.zip(properties(menu, view), properties(menu, next))
            |> Enum.flat_map(fn {old, new} -> if old == new, do: [], else: [new] end)

          send_packets(state, changed)
          %{state | table_menu: %{menu | view: next}}
        end
    end
  end

  defp properties(menu, view), do: MenuPackets.beacon_properties(menu.id, view)

  # The block's compound, empty before its first levels; nil where its owner
  # could not say.
  defp fields(owner, position) do
    case Region.block_entity(owner, position) do
      {:ok, nil} ->
        %{}

      {:ok, %{nbt: nbt}} ->
        case NBT.read(nbt) do
          {:ok, {:compound, fields}} -> fields
          _ -> %{}
        end

      _ ->
        nil
    end
  end

  @doc """
  `ServerboundSetBeaconPacket`: the effects the player chose, for the payment.
  Vanilla disconnects who asks for what the beacon does not give or without
  having paid.
  """
  def choose(%{table_menu: %{kind: :beacon} = menu} = state, payload) do
    {primary, rest} = effect(payload)
    {secondary, <<>>} = effect(rest)

    with %{payments: {%{count: count} = payment}} <- state.inventory,
         :ok <- Region.set_beacon(menu.owner, menu.position, primary, secondary) do
      left = if count > 1, do: %{payment | count: count - 1}
      check(sync(%{state | inventory: %{state.inventory | payments: {left}}}))
    else
      # Nothing paid, or effects the levels do not give.
      refused when is_struct(refused) or refused == {:error, :invalid_effects} ->
        reject(state, Valimc.Text.translatable("multiplayer.disconnect.generic"))

      {:error, _} ->
        state
    end
  end

  def choose(state, _payload), do: state

  defp effect(<<0, rest::binary>>), do: {nil, rest}
  defp effect(<<_, rest::binary>>), do: Wire.take_varint(rest)

  @doc "The menu closed: the payment is thrown out (`BeaconMenu.removed`)."
  def stop(%{table_menu: %{kind: :beacon}, inventory: %{payments: {payment}}} = state)
      when payment != nil do
    case Items.drop(state, %{state.inventory | payments: {nil}}, [payment]) do
      {:ok, state} -> state
      :error -> state
    end
  end

  def stop(state), do: state
end
