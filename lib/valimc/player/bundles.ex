defmodule Valimc.Player.Bundles do
  @moduledoc """
  A bundle in the player's hands (VMC-004b9). The selected item comes from
  `ServerboundSelectBundleItemPacket`. Using a bundle drops its contents
  (`BundleItem.onUseTick`). The click engine (`Valimc.Menus.Click`) handles
  the rest of a bundle's menu behaviour.
  """
  alias Valimc.Menus.{Bundle, Inventory}
  alias Valimc.Player.{CreativeInventory, Items, Statistics, Use}
  alias Valimc.Protocol.{CombatPackets, Packets, Wire}

  import Valimc.Protocol.Codec, only: [send_packets: 2, reject: 2]

  # `getUseDuration`.
  @duration 200

  @doc """
  `ServerboundSelectBundleItemPacket` (slot, index): the index selects an
  item in the bundle in that slot of the open menu. Selecting the selected
  index again, or -1, clears it. An index past the contents has the same
  effect as -1, because a removal then takes the first item.
  """
  def select(state, payload) do
    {slot, rest} = Wire.take_varint(payload)
    {index, <<>>} = Wire.take_varint(rest)

    if index < -1 do
      reject(state, "Invalid bundle item index")
    else
      %{state | inventory: Inventory.select_bundle_item(state.inventory, slot, index)}
    end
  end

  @doc "Whether `stack` starts a bundle's use."
  def handles?(stack), do: Bundle.bundle?(stack)

  @doc "`BundleItem.use`: the use starts, whatever the bundle holds."
  def use(stack, hand), do: Use.bundle(stack, hand, @duration)

  @doc """
  `onUseTick`: drop one item on the first tick, then every second tick
  once ten ticks have passed, thrown as a dropped item is.
  """
  def use_tick(%{active_use: %Use{kind: :bundle, remaining: remaining} = use} = state),
    do: if(drops?(remaining), do: drop_one(state, use.hand), else: state)

  def use_tick(state), do: state

  @doc "Whether the use tick with `remaining` ticks left drops an item."
  def drops?(remaining),
    do: remaining == @duration or (remaining < @duration - 10 and rem(remaining, 2) == 0)

  defp drop_one(state, hand) do
    slot = if hand == :main, do: 36 + state.inventory.selected, else: 45
    bundle = Inventory.held(state.inventory, hand)
    contents = if Bundle.bundle?(bundle), do: Bundle.contents(bundle)

    with [_ | _] <- contents,
         {contents, removed} = Bundle.remove_one(contents, selected(state.inventory, slot)),
         bundle = Bundle.put_contents(bundle, contents),
         inventory =
           %{Inventory.put(state.inventory, slot, bundle) | bundle_selection: nil},
         {:ok, state} <- Items.drop(state, inventory, [removed]) do
      send_packets(state, [Packets.container_slot(inventory.state_id, slot, bundle)])
      Statistics.threw(state, [removed])
      Statistics.used(state, bundle)
      # `playRemoveOneSound` at the player for the others,
      # `playDropContentsSound` at its block's centre for all.
      {x, y, z} = {state.player.x, state.player.y, state.player.z}
      sound(state, "minecraft:item.bundle.remove_one", {x, y, z}, false)
      at = {floor(x) + 0.5, floor(y) + 0.5, floor(z) + 0.5}
      sound(state, "minecraft:item.bundle.drop_contents", at, true)
      state
    else
      :error -> CreativeInventory.resync_inventory(state)
      _ -> state
    end
  end

  defp selected(%{bundle_selection: {slot, index}}, slot), do: index
  defp selected(_inventory, _slot), do: nil

  defp sound(state, name, at, self?) do
    <<seed::signed-64>> = :crypto.strong_rand_bytes(8)
    pitch = 0.8 + :rand.uniform() * 0.4
    packet = CombatPackets.sound(name, "player", at, 0.8, pitch, seed)
    Valimc.Player.Movement.broadcast_player_packet(state, packet)
    if self?, do: send_packets(state, [packet])
  end
end
