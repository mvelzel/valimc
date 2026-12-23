defmodule Valimc.Player.Cooldowns do
  @moduledoc """
  A player's item cooldowns (VMC-037r, `ItemCooldowns`): the ticks left by
  cooldown group, an item's id or the group its `use_cooldown` names. An item
  whose group cools down is not used. The client hears when one starts and
  ends. They are not saved, as vanilla's.
  """
  alias Valimc.Protocol.{ItemStack, ItemTypes, Packets, Wire}
  import Valimc.Protocol.Codec, only: [send_packets: 2]

  @component "minecraft:use_cooldown"

  @doc "Whether `stack` is on cooldown."
  def active?(_state, nil), do: false
  def active?(%{cooldowns: cooldowns}, _stack) when cooldowns == %{}, do: false
  def active?(%{cooldowns: cooldowns}, stack), do: is_map_key(cooldowns, group(stack))
  def active?(_state, _stack), do: false

  @doc "Start `stack`'s cooldown of `ticks`."
  def start(state, stack, ticks) do
    group = group(stack)
    send_packets(state, [packet(group, ticks)])
    %{state | cooldowns: Map.put(state.cooldowns, group, ticks)}
  end

  @doc "`stack` was used: its own `use_cooldown` starts (`UseCooldown.apply`)."
  def used(state, %ItemStack{} = stack) do
    case ItemStack.component(stack, @component) do
      %{"seconds" => seconds} -> start(state, stack, trunc(seconds * 20.0))
      _ -> state
    end
  end

  def used(state, _stack), do: state

  @doc "One player tick."
  def tick(%{cooldowns: cooldowns} = state) when cooldowns != %{} do
    left = Map.new(cooldowns, fn {group, ticks} -> {group, ticks - 1} end)
    {ended, left} = Map.split_with(left, fn {_, ticks} -> ticks <= 0 end)
    if ended != %{}, do: send_packets(state, for({group, _} <- ended, do: packet(group, 0)))
    %{state | cooldowns: left}
  end

  def tick(state), do: state

  defp packet(group, ticks),
    do: Packets.packet("cooldown", [Wire.string(group), Wire.varint(ticks)])

  defp group(%ItemStack{item_id: id} = stack) do
    case ItemStack.component(stack, @component) do
      %{"cooldown_group" => group} when is_binary(group) -> group
      _ -> ItemTypes.item(id)["name"]
    end
  end
end
