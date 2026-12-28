defmodule Valimc.World.Section.Slots do
  @moduledoc """
  The slots commands reach in a section (`SlotProvider`, VMC-053q5): a container
  block's (`Container.getSlot`), a living mob's equipment, a dropped item, what a
  frame or an item display shows and a vehicle's chest (`Entity.getSlot`). `run/3` does a `Valimc.Menus.SlotAccess`
  operation in the callback of the section's owner.
  """
  import Valimc.World.Section
  alias Valimc.Blocks.{Crafter, ItemTransfer}
  alias Valimc.Entity.{Body, NativeBody, Store}
  alias Valimc.Menus.{SlotAccess, SlotRanges}
  alias Valimc.Native
  alias Valimc.Protocol.ItemStack
  alias Valimc.World.Blocks

  alias Valimc.World.Section.{
    Cargo,
    Hangings,
    Jukeboxes,
    Machines,
    Menus,
    Rules,
    Saddlebags
  }

  # Blocks that keep items but are no `Container` themselves.
  @no_containers [nil, :lectern, :campfire]
  # What ValiMC does not hold, or not for commands: the bags of `InventoryCarrier`s.
  @bags Map.new(
          ~w(minecraft:villager minecraft:wandering_trader minecraft:piglin minecraft:pillager),
          &{&1, 300..307}
        )
  # `horse.chest`, and where `horse.0` is (VMC-046c3).
  @chest 499
  @saddlebag 500
  @chested ~w(minecraft:donkey minecraft:mule minecraft:llama minecraft:trader_llama)

  @showing ~w(minecraft:item_frame minecraft:glow_item_frame minecraft:item_display)

  @doc """
  `{{:ok, reply}, state}` of `operation` on `{:block, position}` or `{:entity,
  uuid}`, or `{{:error, reason}, state}`: `:no_container` for a block that is
  none, `:unsupported` for contents ValiMC does not hold, `:gone`.

  Blocks take two operations of `/loot` besides: `{:place, first, stacks}` asks
  `Container.canPlaceItem` and is refused as `:no_slot` when the container has no
  slot `first`, or `{:overflow, size}` when the stacks run past its last one; and `{:insert,
  stacks}` spreads each stack, answering for each whether some of it went in.
  """
  def run(state, {:block, position}, operation) do
    block = Blocks.get(state.blocks, position)

    if Valimc.Blocks.block_entity(block) in @no_containers do
      {{:error, :no_container}, state}
    else
      state = Menus.read_container(state, position)

      case state.containers.entries[position] do
        nil ->
          {{:error, :unsupported}, state}

        entry ->
          {reply, next} = block_slots(operation, entry, block)
          commit(state, position, entry, next, reply)
      end
    end
  end

  def run(state, {:entity, uuid}, operation) do
    store = state.entities.store

    with {:ok, {_, id, _}} <- Store.find(store, uuid) do
      entity_slots(state, id, store.entries[id], uuid, operation)
    else
      _ -> {{:error, :gone}, state}
    end
  end

  # ## Blocks

  defp block_slots({:place, first, stacks}, entry, block) do
    size = size(entry)

    if first in 0..(size - 1) do
      {placed, over} = Enum.split(stacks, size - first)

      {placed, entry} =
        placed
        |> Enum.with_index(first)
        |> Enum.map_reduce(entry, fn {stack, slot}, entry ->
          if accepts?(entry, slot, stack),
            do: {true, set(entry, slot, stack, block)},
            else: {false, entry}
        end)

      {if(over == [], do: {:ok, placed}, else: {:error, {:overflow, size}}), entry}
    else
      {{:error, :no_slot}, entry}
    end
  end

  defp block_slots({:insert, stacks}, entry, block) do
    {placed, entry} =
      Enum.map_reduce(stacks, entry, fn stack, entry ->
        {next, rest, _} = ItemTransfer.add(plain(entry), stack, nil, block)
        {rest != stack, Map.merge(next, Map.take(entry, [:kind]))}
      end)

    {{:ok, placed}, entry}
  end

  defp block_slots(operation, entry, block) do
    get = fn entry, slot ->
      if slot in 0..(size(entry) - 1), do: {:ok, ItemTransfer.stack(entry, slot)}, else: :none
    end

    {reply, entry} =
      SlotAccess.run(operation, entry, {get, &{:ok, set(&1, &2, &3, block)}})

    {{:ok, reply}, entry}
  end

  defp size(entry), do: tuple_size(ItemTransfer.slots(entry))

  # What only keeps a hopper from putting a box into a box.
  defp plain(%{kind: :shulker_box} = entry), do: %{entry | kind: :barrel}
  defp plain(entry), do: entry

  # `Container.canPlaceItem`, of nothing too.
  defp accepts?(%{cooking: _}, slot, nil), do: slot == 0
  defp accepts?(%{brewing: _}, _slot, nil), do: false
  defp accepts?(%{kind: :crafter} = entry, slot, nil), do: Crafter.can_place?(entry, slot, nil)
  defp accepts?(%{kind: kind}, _slot, nil), do: kind not in [:jukebox, :chiseled_bookshelf]
  defp accepts?(_entry, _slot, nil), do: true
  defp accepts?(entry, slot, stack), do: ItemTransfer.can_place?(plain(entry), slot, stack, nil)

  # `setItem`. A bookshelf leaves its slot as it is for anything but a book, and a
  # crafter opens a disabled one.
  defp set(%{kind: :chiseled_bookshelf} = entry, slot, stack, block) do
    if stack == nil or Valimc.Blocks.ChiseledBookshelf.book?(stack),
      do: ItemTransfer.put(entry, slot, stack && %{stack | count: 1}, block),
      else: entry
  end

  defp set(%{kind: :crafter} = entry, slot, stack, block),
    do:
      entry |> Crafter.set_slot_state(slot, true) |> ItemTransfer.put(slot, limited(stack), block)

  defp set(entry, slot, stack, block), do: ItemTransfer.put(entry, slot, limited(stack), block)

  defp limited(nil), do: nil

  defp limited(stack),
    do: %{stack | count: min(stack.count, min(99, ItemStack.max_stack_size(stack)))}

  defp commit(state, _position, entry, entry, reply), do: {reply, state}

  defp commit(state, position, _old, entry, reply) do
    entries = Map.put(state.containers.entries, position, entry)

    case Rules.put_container_entries(state.containers, entries) do
      {:ok, containers, content} ->
        state = Machines.containers_moved(%{state | containers: containers}, content)
        {reply, disc(state, position)}

      _ ->
        {{:error, :unsupported}, state}
    end
  end

  # `notifyItemChangedInJukebox`: a jukebox shows and plays its disc at once.
  defp disc(state, position) do
    with %{kind: :jukebox, slots: {disc}} <- state.containers.entries[position],
         {:ok, state} <- Jukeboxes.set(state, position, disc) do
      state
    else
      _ -> state
    end
  end

  # ## Entities

  defp entity_slots(state, id, %{kind: :item}, _uuid, operation) do
    get = fn state, slot ->
      item = state.entities.store.entries[id]
      if slot == 0, do: {:ok, item && item.stack}, else: :none
    end

    put = fn state, _slot, stack -> set_item(state, id, stack) end
    ok(SlotAccess.run(operation, state, {get, put}))
  end

  defp entity_slots(state, _id, %{body: %Body{data: %{items: _}}}, uuid, operation) do
    with {{:ok, %{slots: slots}}, state} <- Cargo.handle(state, uuid, :view) do
      get = fn slots, slot ->
        if slot in 0..(tuple_size(slots) - 1), do: {:ok, elem(slots, slot)}, else: :none
      end

      put = fn slots, slot, stack -> {:ok, put_elem(slots, slot, limited(stack))} end
      {reply, next} = SlotAccess.run(operation, slots, {get, put})

      if next == slots do
        {{:ok, reply}, state}
      else
        case Cargo.handle(state, uuid, {:put, next}) do
          {:ok, state} -> {{:ok, reply}, state}
          {_, state} -> {{:error, :unsupported}, state}
        end
      end
    else
      {_, state} -> {{:error, :gone}, state}
    end
  end

  defp entity_slots(state, id, %{kind: :mob} = entry, _uuid, operation) do
    cond do
      bag?(entry.body.type, operation) ->
        {{:error, :unsupported}, state}

      not Valimc.Data.EntityTypes.living?(entry.body.type) ->
        ok(SlotAccess.run(operation, state, {fn _, _ -> :none end, nil}))

      true ->
        chested = entry.body.type in @chested

        get = fn state, slot ->
          with false <- chested and slot >= @chest,
               slot when slot != nil <- SlotRanges.equipment(slot),
               %{body: body} <- state.entities.store.entries[id] do
            {:ok, NativeBody.equipment(body)[slot]}
          else
            true -> bagged(state, id, slot)
            _ -> :none
          end
        end

        put = fn state, slot, stack ->
          cond do
            chested and slot >= @chest -> bag(state, id, slot, stack)
            SlotAccess.wears?(slot, stack) -> equip(state, id, SlotRanges.equipment(slot), stack)
            true -> :refused
          end
        end

        ok(SlotAccess.run(operation, state, {get, put}))
    end
  end

  # What a frame or an item display shows.
  defp entity_slots(state, id, %{body: %Body{type: type}}, uuid, operation)
       when type in @showing do
    get = fn state, slot ->
      if slot == 0, do: {:ok, state.entities.store.entries[id].body.data.item}, else: :none
    end

    put = fn state, _slot, stack ->
      with :pass <- Hangings.fill(state, uuid, stack), do: :refused
    end

    ok(SlotAccess.run(operation, state, {get, put}))
  end

  defp entity_slots(state, _id, _entry, _uuid, operation),
    do: ok(SlotAccess.run(operation, state, {fn _, _ -> :none end, nil}))

  # A donkey's or llama's chest (`AbstractChestedHorse.getSlot`): the chest
  # itself, then what is in it.
  defp bagged(state, id, slot) do
    with {:ok, slots} <- Saddlebags.slots(state, id) do
      size = tuple_size(slots) - 2

      cond do
        slot == @chest -> {:ok, if(size > 0, do: ItemStack.new("chest"))}
        slot - @saddlebag < size -> {:ok, elem(slots, slot - @saddlebag + 2)}
        true -> :none
      end
    end
  end

  @chest_item Valimc.Protocol.ItemTypes.id("chest")
  defp bag(state, id, @chest, nil), do: Saddlebags.load(state, id, [{-1, false}])

  defp bag(state, id, @chest, %{item_id: @chest_item}),
    do: Saddlebags.load(state, id, [{-1, true}])

  defp bag(_state, _id, @chest, _stack), do: :refused

  defp bag(state, id, slot, stack),
    do: Saddlebags.load(state, id, [{slot - @saddlebag + 2, limited(stack)}])

  defp ok({reply, state}), do: {{:ok, reply}, state}

  defp bag?(type, operation) do
    slots =
      case operation do
        {:place, first, stacks} -> Enum.take(first..(first + 15), length(stacks))
        {:exchange, changes} -> Enum.map(changes, &elem(&1, 0))
        _ -> elem(operation, 1)
      end

    bag = Map.get(@bags, type, [])
    Enum.any?(slots, &(&1 in bag))
  end

  # A dropped item of nothing is gone with its next tick.
  defp set_item(state, id, stack) do
    store = state.entities.store

    with %{revision: revision} <- store.entries[id],
         {:ok, store} <- item(store, id, revision, stack) do
      {:ok, put_entities(state, store)}
    else
      _ -> :refused
    end
  end

  defp item(store, id, revision, nil), do: Store.remove(store, store.epoch, id, revision)

  defp item(store, id, revision, stack) do
    with {:ok, store, _} <- Store.replace(store, store.epoch, id, revision, stack),
         do: {:ok, store}
  end

  @doc "Mob `id` wears or holds `stack` (or nothing) in `slot`: `{:ok, state}` or an error."
  def equip(state, id, slot, stack) do
    store = state.entities.store
    %{body: body} = entry = store.entries[id]

    if Store.native_entry?(entry) do
      case Native.mob_section_set_slot(entry.native, id, Atom.to_string(slot), stack) do
        {:ok, {true, events, {position, row}}} ->
          {:ok, put_entities(state, Store.native_change(store, id, position, row, events))}

        _ ->
          :refused
      end
    else
      equipment =
        if stack,
          do: Map.put(body.mob.equipment, slot, stack),
          else: Map.delete(body.mob.equipment, slot)

      body = %{body | mob: %{body.mob | equipment: equipment}}
      {:ok, put_entities(state, Store.change_body(store, id, body))}
    end
  end
end
