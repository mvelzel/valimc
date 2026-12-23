defmodule Valimc.Player.Cargo do
  @moduledoc """
  A player's menu of a vehicle's chest (VMC-046a3): a three-row chest menu, or
  a hopper minecart's (VMC-046b3), over the slots the vehicle's body keeps
  (`Valimc.World.Section.Cargo`), in the group that hosts both. A horse's or
  llama's gear and chest are one more such menu (VMC-046c3,
  `HorseInventoryMenu`, `Valimc.World.Section.Saddlebags`).

  A click reads the slots, plans over them and the inventory, and writes
  them back in one callback, so two players at one chest never move the same
  stack and one frame holds both sides. The menu looks at the chest once a
  tick (`broadcastChanges`), follows it into another section and closes once
  it is gone or further than 4 blocks past the player's reach; a horse's too
  when it gets or loses its chest.
  """
  alias Valimc.Entity.Vehicle
  alias Valimc.Living.{Attributes, Interaction}
  alias Valimc.Menus.{Click, Inventory, Menu}
  alias Valimc.Menus.Packets, as: MenuPackets

  alias Valimc.Player.{
    Attack,
    CreativeInventory,
    Items,
    ItemUse,
    Menus,
    Mining,
    Noise,
    Statistics
  }

  alias Valimc.Protocol.Packets
  alias Valimc.World.Region
  alias Valimc.World.Section.Mounts

  import Valimc.Protocol.Codec, only: [send_packets: 2]

  @doc "Open the chest of vehicle `uuid` at its section's `owner` (`openMenu`)."
  def open(state, owner, uuid) do
    %{game_mode: %{current: mode}} = player = state.player
    spectator = mode == :spectator

    grant = %{
      player: player.uuid,
      spectator: spectator,
      luck: Attributes.luck(player.living.effects, player.living.attributes)
    }

    case Region.cargo(owner, uuid, {:open, grant}) do
      {:ok, view} ->
        unless spectator or kind(view) == :mount,
          do: Region.mob_event(owner, {:anger, {:player, player.uuid}, true})

        show(state, owner, uuid, view)

      :sealed ->
        text = Valimc.Text.translatable("container.spectatorCantOpen")
        send_packets(state, [Packets.overlay(Valimc.Text.style(text, [{"color", "red"}]))])
        state

      _ ->
        state
    end
  end

  @doc "What the vehicle the player rides holds, if it has a menu."
  def open_ridden(%{life_stage: :alive, player: %{vehicle: %{} = vehicle}} = state) do
    with true <- Vehicle.slots(vehicle.type) > 0 or Mounts.horse?(vehicle.type),
         {:ok, owner} <- Attack.owner(state, vehicle.id) do
      open(state, owner, vehicle.uuid)
    else
      _ -> state
    end
  end

  def open_ridden(state), do: state

  defp show(state, owner, uuid, view) do
    state = if state.table_menu, do: Menus.close(state), else: state
    id = rem(state.table_counter, 127) + 1
    inventory = state.inventory |> Inventory.cancel_drag() |> Inventory.advance()
    state = state |> ItemUse.stop_item_use() |> Mining.cancel_mining()

    menu = %{
      kind: :vehicle,
      id: id,
      owner: owner,
      uuid: uuid,
      entity: view.id,
      at: place(view.box),
      view: %{kind: kind(view), slots: view.slots, mount: view[:mount]}
    }

    {opened, shown} =
      case kind(view) do
        :mount ->
          {MenuPackets.open_mount(id, view.mount, view.id),
           MenuPackets.mount_inventory(id, view.mount, view.slots, inventory)}

        :hopper ->
          {MenuPackets.open_machine(id, :hopper, view.title),
           MenuPackets.machine_inventory(id, :hopper, view.slots, inventory)}

        :barrel ->
          {MenuPackets.open_storage(id, :barrel, view.title),
           MenuPackets.storage_inventory(id, :barrel, view.slots, inventory)}
      end

    send_packets(state, [
      opened,
      shown,
      Packets.cursor(inventory.carried)
    ])

    if kind(view) != :mount, do: Noise.make_near(state.player, :container_open, menu.at)
    %{state | inventory: inventory, table_menu: menu, table_counter: id}
  end

  defp place({x0, y0, z0, x1, _y1, z1}), do: {(x0 + x1) / 2, y0, (z0 + z1) / 2}

  @doc "The menu closes (`stopOpen`)."
  def closed(%{player: player, table_menu: %{kind: :vehicle, at: at, view: view}}) do
    if view.kind != :mount and player.game_mode.current != :spectator,
      do: Noise.make_near(player, :container_close, at)

    :ok
  end

  def closed(_state), do: :ok

  defp kind(%{mount: %{}}), do: :mount
  defp kind(%{slots: slots}) when tuple_size(slots) == 5, do: :hopper
  defp kind(_view), do: :barrel

  defp menu(view) do
    case kind(view) do
      :mount -> Menu.mount(view.mount)
      :hopper -> Menu.machine(:hopper)
      :barrel -> Menu.storage(:barrel)
    end
  end

  @doc "A player tick's check: the menu closes, follows or shows what changed."
  def check(%{table_menu: menu} = state) do
    case look(state) do
      {:ok, state, %{slots: slots}} when slots != menu.view.slots ->
        CreativeInventory.resync_inventory(shown(state, slots), drag: :keep)

      {:ok, state, _} ->
        state

      :busy ->
        state

      :gone ->
        Menus.close(state)
    end
  end

  # The chest as it is now, where it is now (`stillValid`).
  defp look(%{table_menu: menu} = state) do
    with true <- state.life_stage == :alive,
         {:ok, owner, view} <- find(state, menu),
         true <- tuple_size(view.slots) == tuple_size(menu.view.slots) do
      if Interaction.within_box?(state.player, view.box, 4.0),
        do: {:ok, %{state | table_menu: %{menu | owner: owner}}, view},
        else: :gone
    else
      :busy -> :busy
      _ -> :gone
    end
  end

  defp find(state, %{owner: owner, uuid: uuid, entity: id}) do
    with :gone <- Region.cargo(owner, uuid, :view),
         # It may have gone into another section.
         {:ok, owner} <- Attack.owner(state, id) do
      answer(Region.cargo(owner, uuid, :view), owner)
    else
      :none -> :gone
      reply -> answer(reply, owner)
    end
  end

  defp answer({:ok, view}, owner), do: {:ok, owner, view}
  defp answer(other, _owner), do: other

  defp shown(state, slots), do: put_in(state.table_menu.view.slots, slots)

  @doc "A click in the menu."
  def click(state, %{action: action, slot: slot, button: button}) do
    with {:ok, state, %{slots: slots} = view} <- look(state),
         menu = state.table_menu,
         {:ok, next, inventory, drops} <-
           Click.plan(menu(view), slots, state.inventory, action, slot, button),
         :ok <- write(menu, slots, next) do
      case Items.drop(state, inventory, drops) do
        {:ok, state} ->
          Statistics.threw(state, drops)
          CreativeInventory.resync_inventory(shown(state, next), drag: :keep)

        :error ->
          :ok = write(menu, next, slots)
          CreativeInventory.resync_inventory(state)
      end
    else
      :gone -> Menus.close(state)
      _ -> CreativeInventory.resync_inventory(state)
    end
  end

  defp write(_menu, slots, slots), do: :ok
  defp write(menu, _slots, next), do: Region.cargo(menu.owner, menu.uuid, {:put, next})
end
