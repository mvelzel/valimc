defmodule Valimc.Blocks.ItemTransfer do
  @moduledoc """
  Moving stacks into and out of owned containers as vanilla's hoppers and
  droppers do (`HopperBlockEntity.addItem`, `tryMoveInItem`,
  `tryTakeInItemFromSlot`, `isFullContainer`, VMC-049a), over container
  entries: a chest's or a machine's plain slots, or a furnace's three, which
  it reaches by face (`AbstractFurnaceBlockEntity` as a `WorldlyContainer`:
  input from above, fuel from the sides, result and an empty bucket below).

  A side is the face of the container the stack passes through (`:down`,
  `:up`, `:north`, `:south`, `:west`, `:east`), or nil for a plain insert
  (an item entity's, or into a hopper from above). A furnace entry is
  edited with its block state (`Cooking.edit_slots/3`): a new input resets
  its progress, as `setItem` does. A composter's (`Composter.container/1`,
  VMC-043n2) is its block alone: an item rolls for a layer as it goes in.
  """
  alias Valimc.Blocks.{Brewing, Composter, Cooking}
  alias Valimc.Protocol.{Data, ItemStack, ItemTypes}

  @bucket Data.item("bucket")
  @bottom_takeable MapSet.new(
                     Data.tags()["minecraft:item"]["minecraft:furnace_fuel_bottom_takeable"]
                   )
  @hopper_cooldown 8

  @doc "The slots a side reaches (`getSlots`)."
  def slots_for(%{cooking: %Cooking{}}, :down), do: [2, 1]
  def slots_for(%{cooking: %Cooking{}}, :up), do: [0]
  def slots_for(%{cooking: %Cooking{}}, side) when side != nil, do: [1]

  def slots_for(%{cooking: %Cooking{slots: slots}}, nil),
    do: Enum.to_list(0..(tuple_size(slots) - 1))

  # `BrewingStandBlockEntity.getSlotsForFace` (VMC-034o): the ingredient from
  # above, bottles and fuel from the sides, bottles and the ingredient below.
  def slots_for(%{brewing: %Brewing{}}, :up), do: [3]
  def slots_for(%{brewing: %Brewing{}}, :down), do: [0, 1, 2, 3]
  def slots_for(%{brewing: %Brewing{}}, side) when side != nil, do: [0, 1, 2, 4]
  def slots_for(%{brewing: %Brewing{}}, nil), do: [0, 1, 2, 3, 4]

  # `ComposterBlock.getContainer` (VMC-043n2): in from above until it is full,
  # out below once it is ready; a full one has no slot at all.
  def slots_for(%{kind: :composter, block: block}, side) do
    if (side == :up and Composter.takes?(block)) or (side == :down and Composter.ready?(block)),
      do: [0],
      else: []
  end

  def slots_for(%{slots: slots}, _side), do: Enum.to_list(0..(tuple_size(slots) - 1))

  @doc "The stack in `slot`."
  def stack(%{cooking: %Cooking{slots: slots}}, slot), do: elem(slots, slot)
  def stack(%{brewing: %Brewing{slots: slots}}, slot), do: elem(slots, slot)

  def stack(%{kind: :composter, block: block}, 0),
    do: if(Composter.ready?(block), do: Composter.produce())

  def stack(%{slots: slots}, slot), do: elem(slots, slot)

  @doc "The entry's slots."
  def slots(%{cooking: %Cooking{slots: slots}}), do: slots
  def slots(%{brewing: %Brewing{slots: slots}}), do: slots
  def slots(%{slots: slots}), do: slots

  @doc "Whether every slot is empty (`Container.isEmpty`)."
  def empty?(entry), do: Enum.all?(Tuple.to_list(slots(entry)), &is_nil/1)

  @doc "A hopper's `inventoryFull`: every slot holds a full stack."
  def full?(%{slots: slots}),
    do:
      Enum.all?(Tuple.to_list(slots), fn
        nil -> false
        stack -> stack.count == ItemStack.max_stack_size(stack)
      end)

  @doc "`isFullContainer`: every slot `side` reaches holds a full stack."
  def full?(entry, side) do
    Enum.all?(slots_for(entry, side), fn slot ->
      case stack(entry, slot) do
        nil -> false
        stack -> stack.count >= ItemStack.max_stack_size(stack)
      end
    end)
  end

  @doc "`canPlaceItem` with `canPlaceItemThroughFace`: whether `slot` takes `stack`."
  def can_place?(%{cooking: %Cooking{slots: {_, fuel, _}}}, slot, stack, _side) do
    case slot do
      2 -> false
      1 -> fuel?(stack) or (stack.item_id == @bucket and not match?(%{item_id: @bucket}, fuel))
      _ -> true
    end
  end

  # `BrewingStandBlockEntity.canPlaceItem`: fuel, a reagent, or a potion input
  # into an empty bottle slot.
  def can_place?(%{brewing: %Brewing{slots: slots}}, slot, stack, _side) do
    case slot do
      4 -> Brewing.fuel?(stack)
      3 -> Brewing.reagent?(stack)
      _ -> Brewing.potion_input?(stack) and elem(slots, slot) == nil
    end
  end

  # `ShulkerBoxBlockEntity.canPlaceItemThroughFace` (VMC-032c2): no shulker
  # box goes into another.
  def can_place?(%{kind: :shulker_box}, _slot, stack, _side),
    do: not Valimc.Blocks.ShulkerBox.item?(stack)

  # `JukeboxBlockEntity.canPlaceItem` (VMC-032c6a): a disc into an empty jukebox.
  def can_place?(%{kind: :jukebox, slots: {current}}, _slot, stack, _side),
    do: current == nil and Valimc.Blocks.Jukebox.playable?(stack)

  # `CrafterBlockEntity.canPlaceItem` (VMC-032c6e): enabled slots only, the
  # least filled first.
  def can_place?(%{kind: :crafter} = crafter, slot, stack, _side),
    do: Valimc.Blocks.Crafter.can_place?(crafter, slot, stack)

  # `ChiseledBookShelfBlockEntity` (VMC-032c6b): a book into an empty slot
  # (its stack size is one).
  def can_place?(%{kind: :chiseled_bookshelf, slots: slots}, slot, stack, _side),
    do: elem(slots, slot) == nil and Valimc.Blocks.ChiseledBookshelf.book?(stack)

  # A shelf's slots hold at most 99 (`Container.getMaxStackSize`).
  def can_place?(%{kind: :shelf, slots: slots}, slot, stack, _side) do
    case elem(slots, slot) do
      nil -> true
      current -> current.count < min(99, ItemStack.max_stack_size(stack))
    end
  end

  def can_place?(_entry, _slot, _stack, _side), do: true

  @doc "`canTakeItemThroughFace`: a furnace gives only buckets from its fuel below."
  def can_take?(%{cooking: %Cooking{}}, 1, stack, :down),
    do: MapSet.member?(@bottom_takeable, stack.item_id)

  # A brewing stand's ingredient leaves only as an empty bottle.
  def can_take?(%{brewing: %Brewing{}}, 3, stack, _side),
    do: stack.item_id == Data.item("glass_bottle")

  def can_take?(_entry, _slot, _stack, _side), do: true

  @doc """
  `addItem(from, container, stack, side)`: `{entry, remainder, woke?}`, the
  container with what fitted, the rest of `stack` (nil when all fitted) and
  whether a stack went into the container while it was empty (a hopper
  receiving into its empty inventory takes a cooldown, `tryMoveInItem`).
  `block` is a furnace's state (its recipes), else ignored.
  """
  def add(entry, stack, side, block \\ nil)

  # `ComposterBlock.InputContainer`: one item, whether or not it adds a layer.
  def add(%{kind: :composter} = entry, stack, side, _block) do
    chance = Composter.chance(stack)

    if chance != nil and side == :up and Composter.takes?(entry.block) do
      {to, data} = Composter.fill(entry.block, chance, :rand.uniform(100) - 1)
      rest = if stack.count > 1, do: %{stack | count: stack.count - 1}
      {Composter.step(entry, to, data), rest, false}
    else
      {entry, stack, false}
    end
  end

  def add(entry, stack, side, block) do
    Enum.reduce_while(slots_for(entry, side), {entry, stack, false}, fn
      _slot, {_, nil, _} = done ->
        {:halt, done}

      slot, {current, stack, woke} ->
        {next, rest, moved?} = move_in(current, stack, slot, side, block)
        woke = woke or (moved? and empty?(current))
        {:cont, {next, rest, woke}}
    end)
  end

  # `tryMoveInItem`: into an empty slot whole, else merged up to the stack's
  # maximum.
  defp move_in(entry, stack, slot, side, block) do
    current = stack(entry, slot)

    cond do
      not can_place?(entry, slot, stack, side) ->
        {entry, stack, false}

      current == nil ->
        {put(entry, slot, stack, block), nil, true}

      current.count <= ItemStack.max_stack_size(current) and ItemStack.same_item?(current, stack) ->
        moved = min(stack.count, ItemStack.max_stack_size(stack) - current.count)

        if moved > 0 do
          entry = put(entry, slot, %{current | count: current.count + moved}, block)

          {entry, if(stack.count == moved, do: nil, else: %{stack | count: stack.count - moved}),
           true}
        else
          {entry, stack, false}
        end

      true ->
        {entry, stack, false}
    end
  end

  @doc """
  `tryTakeInItemFromSlot` for each slot `side` reaches, in order, until one
  moves: one item from `source` into `target` (a plain insert).
  `{:ok, source, target, woke?}` or `:none`; `{:lost, source}` for a
  composter whose bone meal finds no room: taking it out emptied the block
  (`OutputContainer.setChanged`), and it is gone.
  """
  def take(source, target, side, source_block \\ nil)

  def take(%{kind: :composter} = source, target, side, _source_block) do
    if slots_for(source, side) != [] and side == :down do
      emptied = Composter.step(source, Composter.state(0), nil)

      case add(target, Composter.produce(), nil) do
        {target, nil, woke} -> {:ok, emptied, target, woke}
        _ -> {:lost, emptied}
      end
    else
      :none
    end
  end

  def take(source, target, side, source_block) do
    Enum.find_value(slots_for(source, side), :none, fn slot ->
      with %ItemStack{} = stack <- stack(source, slot),
           true <- can_take?(source, slot, stack, side),
           true <- takes_from?(source, target, stack),
           {target, nil, woke} <- add(target, %{stack | count: 1}, nil) do
        rest = if stack.count == 1, do: nil, else: %{stack | count: stack.count - 1}
        {:ok, put(source, slot, rest, source_block), target, woke}
      else
        _ -> nil
      end
    end)
  end

  # `JukeboxBlockEntity.canTakeItem`: only into a container with an empty slot.
  defp takes_from?(%{kind: :jukebox}, target, _stack),
    do: Enum.any?(Tuple.to_list(slots(target)), &is_nil/1)

  # `ChiseledBookShelfBlockEntity.canTakeItem`: into a container with an
  # empty slot or one the book merges into.
  defp takes_from?(%{kind: :chiseled_bookshelf}, target, book) do
    Enum.any?(Tuple.to_list(slots(target)), fn
      nil ->
        true

      stack ->
        ItemStack.same_item?(book, stack) and
          stack.count + book.count <= ItemStack.max_stack_size(stack)
    end)
  end

  defp takes_from?(_source, _target, _stack), do: true

  @doc "A hopper's cooldown after a stack woke it: 8, one less when it already ticked (`tryMoveInItem`)."
  def woken_cooldown(%{cooldown: cooldown} = hopper, skip?) do
    if cooldown > @hopper_cooldown,
      do: hopper,
      else: %{hopper | cooldown: @hopper_cooldown - if(skip?, do: 1, else: 0)}
  end

  @doc "Set `slot` to `stack` (`setItem`)."
  def put(%{cooking: %Cooking{} = cooking} = entry, slot, stack, block) do
    slots = put_elem(cooking.slots, slot, stack)

    if slot == 0 do
      {:ok, cooking} = Cooking.edit_slots(cooking, slots, block)
      %{entry | cooking: cooking}
    else
      %{entry | cooking: %{cooking | slots: slots}}
    end
  end

  def put(%{brewing: %Brewing{} = brewing} = entry, slot, stack, _block),
    do: %{entry | brewing: %{brewing | slots: put_elem(brewing.slots, slot, stack)}}

  # `ChiseledBookShelfBlockEntity.updateState` (VMC-032c6b): the slot a book
  # went into or out of is the last one touched.
  def put(%{kind: :chiseled_bookshelf, slots: slots} = entry, slot, stack, _block),
    do: %{entry | slots: put_elem(slots, slot, stack), last: slot}

  def put(%{slots: slots} = entry, slot, stack, _block),
    do: %{entry | slots: put_elem(slots, slot, stack)}

  # `has(DataComponents.COOKING_FUEL)`; a patched fuel ValiMC cannot burn is
  # refused.
  defp fuel?(%ItemStack{item_id: item, components: components, removed: removed}) do
    not Map.has_key?(components, "minecraft:cooking_fuel") and
      not MapSet.member?(removed, "minecraft:cooking_fuel") and
      MapSet.member?(ItemTypes.defaults(item).present, "minecraft:cooking_fuel")
  end
end
