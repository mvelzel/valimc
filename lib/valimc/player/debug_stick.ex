defmodule Valimc.Player.DebugStick do
  @moduledoc """
  The debug stick (`DebugStickItem`, VMC-054d) in the hand of a creative
  operator: a hit on a block selects the next of its properties, which the
  stick remembers for that block, and a use gives that property its next
  value, backwards while sneaking. Nothing around the block hears of it.
  """
  alias Valimc.Data.{BlockChange, Blocks}
  alias Valimc.Player.{Books, CommandBlocks, Input}
  alias Valimc.Protocol.{ItemStack, ItemTypes, Packets}
  alias Valimc.Text
  alias Valimc.World.{Region, View}

  import Valimc.Protocol.Codec, only: [send_packets: 2]

  @stick ItemTypes.id("debug_stick")
  @state "minecraft:debug_stick_state"

  def stick?(%ItemStack{item_id: @stick}), do: true
  def stick?(_), do: false

  @doc "A hit of `stick`, in the main hand, on the block at `position`: its next property."
  def select(state, position, stack) do
    with {block, name, properties, chosen} <- at(state, position, stack) do
      names = Enum.map(properties, &elem(&1, 0))
      property = step(names, chosen[name], backward?(state))
      remembered = chosen |> Map.put(name, property) |> Enum.sort()
      stack = %{stack | components: Map.put(stack.components, @state, remembered)}
      told(state, "select", [property, Map.new(Blocks.properties(block))[property]])
      Books.replace(state, 36 + state.inventory.selected, stack)
    else
      _ -> state
    end
  end

  @doc """
  A use of `stack` on the block at `position`, which `owner` holds: the next
  value of the property it remembers, or of the first. Whether it did it.
  """
  def cycle(state, owner, position, stack) do
    with {block, name, [{first, _} | _] = properties, chosen} <- at(state, position, stack) do
      property = Map.get(chosen, name, first)
      {_, values} = List.keyfind(properties, property, 0)
      now = Map.new(Blocks.properties(block))[property]
      value = step(Tuple.to_list(values), now, backward?(state))
      next = BlockChange.changed(block, %{property => value})

      case Region.edit_blocks(owner, [{:edit, position, block, next, nil, [:known_shape]}]) do
        {:ok, _} ->
          told(state, "update", [property, value])
          true

        _ ->
          false
      end
    else
      _ -> false
    end
  end

  # The block, its name and properties, and what the stick remembers.
  defp at(state, position, stack) do
    with true <- CommandBlocks.operator?(state),
         block when is_integer(block) <- View.block(View.new(state.player.dimension), position),
         name = "minecraft:" <> Blocks.name(Blocks.block_id(block)),
         {name, [_ | _] = properties} <-
           {name, Blocks.definitions(String.replace_prefix(name, "minecraft:", ""))},
         chosen when is_list(chosen) <- ItemStack.component(stack, @state) do
      {block, name, properties, Map.new(chosen)}
    else
      {name, []} ->
        told(state, "empty", [name])
        nil

      _ ->
        nil
    end
  end

  # `Util.findNextInIterable` and `findPreviousInIterable`, which go round.
  defp step(all, current, backward) do
    all = if backward, do: Enum.reverse(all), else: all

    case Enum.drop_while(all, &(&1 != current)) do
      [_, next | _] -> next
      _ -> hd(all)
    end
  end

  defp backward?(state), do: Input.pressed?(state.player.input, :shift)

  defp told(state, key, arguments) do
    text = Text.translatable("item.minecraft.debug_stick." <> key, arguments)
    send_packets(state, [Packets.overlay(text)])
  end
end
