defmodule Valimc.Blocks.Shelf do
  @moduledoc """
  Shelves (`ShelfBlock`, `ShelfBlockEntity`, VMC-032c6b): an owned holder
  entry (`Valimc.Blocks.Holders`) of three slots and `align`
  (`align_items_to_bottom`, which only imported shelves set).

  - A main-hand click on the front face picks a slot, one row of three
    (`Valimc.Blocks.SlotHit`). An unpowered shelf swaps the held stack with
    the slot (`swapSingleItem`; a creative player putting into an empty slot
    keeps the stack) and plays `block.shelf.take_item`, `single_swap` or
    `place_item`.
  - A powered shelf swaps the hotbar with its chain, up to three powered
    shelves side by side facing the same way (`side_chain`): the chain's
    nine slots, left to right, with hotbar slots 0 to 8, aligned right
    (`swapHotbar`), and plays `block.shelf.multi_swap`.
  - A comparator behind the shelf reads one bit per filled slot; the update
    tag (`Items`, `align_items_to_bottom`) shows the items.
  """
  use Valimc.Blocks.Behaviour
  alias Valimc.Blocks.SlotHit
  alias Valimc.Data.Blocks
  alias Valimc.Protocol.ItemStack

  @impl true
  def block_entity(_state), do: :shelf

  @doc "Whether a block state is a shelf."
  def shelf?(state), do: is_integer(state) and Blocks.class(state) == "ShelfBlock"

  @doc "The slot a click on `face` at `cursor` hits, or nil."
  def hit(state, face, cursor), do: SlotHit.slot(face, cursor, facing(state), 1, 3)

  def facing(state), do: property(state, "facing")
  def powered?(state), do: property(state, "powered") == "true"
  def part(state), do: property(state, "side_chain")

  @doc """
  A main-hand use of an unpowered shelf holding `slots`, hitting `slot`,
  with `held` (`swapSingleItem`): `{:swap, slots, hand, sound}`, the shelf's
  slots and the hand's stack after, or `:pass` when nothing moved.
  """
  def swap(slots, slot, held, infinite) do
    removed = elem(slots, slot)
    hand = if infinite and removed == nil, do: held, else: removed

    sound =
      cond do
        removed != nil and held == nil -> "minecraft:block.shelf.take_item"
        removed != nil -> "minecraft:block.shelf.single_swap"
        held != nil -> "minecraft:block.shelf.place_item"
        true -> nil
      end

    if sound, do: {:swap, put_elem(slots, slot, held), hand, sound}, else: :pass
  end

  @doc """
  The hotbar swap of a chain (`swapHotbar`): `shelves` are the chain's
  slots, left to right, and `hotbar` the nine hotbar stacks. Returns the
  shelves' slots and the hotbar after, and whether anything moved.
  """
  def swap_hotbar(shelves, hotbar) do
    count = length(shelves)

    {shelves, hotbar, moved} =
      shelves
      |> Enum.with_index()
      |> Enum.reduce({[], hotbar, false}, fn {slots, index}, {done, hotbar, moved} ->
        {slots, hotbar, moved} =
          Enum.reduce(0..2, {slots, hotbar, moved}, fn slot, {slots, hotbar, moved} ->
            target = 9 - (count - index) * 3 + slot
            placed = elem(hotbar, target)
            removed = elem(slots, slot)

            if placed != nil or removed != nil,
              do: {put_elem(slots, slot, placed), put_elem(hotbar, target, removed), true},
              else: {slots, hotbar, moved}
          end)

        {[slots | done], hotbar, moved}
      end)

    {Enum.reverse(shelves), hotbar, moved}
  end

  @doc """
  The chain a powered shelf at `position` belongs to (`getAllBlocksConnectedTo`),
  left to right, reading cells by `block_at`; empty when it is not powered.
  """
  def chain(position, state, block_at) do
    if connectable?(state) do
      facing = facing(state)
      left = walk(position, facing, left_of(facing), "left", block_at)
      right = walk(position, facing, right_of(facing), "right", block_at)
      Enum.reverse(left) ++ [position] ++ right
    else
      []
    end
  end

  # `addBlocksConnectingTowards`: up to two steps while the neighbour
  # connects towards `end_part`, stopping after a chain end.
  defp walk({x, y, z}, facing, {dx, dz}, end_part, block_at) do
    Enum.reduce_while(1..2, [], fn steps, acc ->
      position = {x + dx * steps, y, z + dz * steps}
      state = block_at.(position)

      part =
        if connectable?(state) and facing(state) == facing, do: part(state)

      acc = if part in ["center", end_part], do: [position | acc], else: acc
      if part == "center", do: {:cont, acc}, else: {:halt, acc}
    end)
    |> Enum.reverse()
  end

  # `isConnectable`: a powered wooden shelf.
  defp connectable?(state), do: shelf?(state) and powered?(state)

  # `getClockWise` (left) and `getCounterClockWise` (right) of the facing.
  defp left_of("north"), do: {1, 0}
  defp left_of("east"), do: {0, 1}
  defp left_of("south"), do: {-1, 0}
  defp left_of("west"), do: {0, -1}
  defp right_of(facing), do: left_of(facing) |> then(fn {dx, dz} -> {-dx, -dz} end)

  @doc """
  Whether a comparator at `{dx, dz}` from the shelf (one or two cells away)
  reads it (`getAnalogOutputSignal` gives 0 but behind the shelf).
  """
  def behind?(state, {dx, dz}) do
    {fx, fz} = step(facing(state))
    sign(dx) == -fx and sign(dz) == -fz
  end

  defp step("north"), do: {0, -1}
  defp step("south"), do: {0, 1}
  defp step("west"), do: {-1, 0}
  defp step("east"), do: {1, 0}

  defp sign(n) when n > 0, do: 1
  defp sign(n) when n < 0, do: -1
  defp sign(_), do: 0

  @doc "The update tag (`getUpdateTag`): `Items` and `align_items_to_bottom`, network NBT."
  def update_tag(slots, align) do
    Valimc.Data.NBT.encode(
      {:compound,
       %{
         "Items" => Valimc.Blocks.Campfire.items_tag(slots),
         "align_items_to_bottom" => {:byte, if(align, do: 1, else: 0)}
       }}
    )
    |> IO.iodata_to_binary()
  end

  @doc "Whether a stack fits a shelf slot whole (`setItemNoUpdate` limits it to 99)."
  def fits?(%ItemStack{count: count}), do: count <= 99
  def fits?(nil), do: true

  defp property(state, name) do
    case List.keyfind(Blocks.properties(state), name, 0) do
      {_, value} -> value
      nil -> nil
    end
  end
end
