defmodule Valimc.Menus.Click do
  @moduledoc """
  The one click engine (VMC-077i2): vanilla's `AbstractContainerMenu.doClick`
  over a menu's slot description (`Valimc.Menus.Menu`), for the player's inventory,
  a crafting table, chests and furnaces alike. Every gesture: pick up and put
  down (buttons 0 and 1, and outside the window to drop), shift-click, number
  and offhand swaps, creative clone, throw, drag (`quick_craft`) and
  double-click collect, plus the crafting result's gestures.

  Pure: `plan/6` returns the storage (a chest's or furnace's slot tuple, nil
  for the player's own menus), the inventory with its state id advanced, and
  at most five stacks to drop into the world, which the caller commits. A
  swap of a stack larger than its item allows, or a click on a furnace's
  result with an item that has its own click behaviour (bundles), is refused,
  not planned.
  """
  alias Valimc.Menus.{Bundle, Cartography, Inventory, Loom, MapItems, Menu, Stonecutter}
  alias Valimc.Protocol.{ItemStack, ItemTypes}

  @max_bytes 1_048_576
  @max_drops 5

  @doc "`{:ok, storage, inventory, drops}` or `{:error, reason}`."
  def plan(%Menu{} = menu, storage, %Inventory{} = inventory, action, wire, button) do
    with :ok <- contents?(menu, storage, inventory),
         {:ok, address} <- address(menu, action, wire),
         local = local_selection(inventory.bundle_selection, wire, address),
         {:ok, {storage, next}, drops} <-
           gesture(
             menu,
             {storage, %{inventory | bundle_selection: local}},
             action,
             address,
             button
           ) do
      selection =
        if local != nil and next.bundle_selection == nil,
          do: nil,
          else: inventory.bundle_selection

      finish(storage, %{next | bundle_selection: selection}, drops)
    end
  rescue
    _ -> {:error, :invalid_click}
  catch
    _, _ -> {:error, :invalid_click}
  end

  @doc "The same click, refused when it would drop anything: `{:ok, storage, inventory}`."
  def plan_without_drops(menu, storage, inventory, action, wire, button) do
    case plan(menu, storage, inventory, action, wire, button) do
      {:ok, storage, inventory, []} -> {:ok, storage, inventory}
      {:ok, _, _, [_ | _]} -> {:error, :world_drop_required}
      error -> error
    end
  end

  # The bundle selected in the clicked slot (`ServerboundSelectBundleItemPacket`),
  # by the clicked address while the click runs.
  defp local_selection({wire, index}, wire, address), do: {address, index}
  defp local_selection(_selection, _wire, _address), do: nil

  # A drag passes over slots that are not the menu's: they are not targets.
  defp address(menu, action, wire) do
    case Menu.address(menu, wire) do
      {:ok, address} -> {:ok, address}
      _ when action == :quick_craft -> {:ok, :none}
      error -> error
    end
  end

  defp contents?(%Menu{kind: kind}, nil, inventory) when kind in [:inventory, :table] do
    if kind == :table and inventory.table_inputs == nil, do: {:error, :table_not_open}, else: :ok
  end

  defp contents?(menu, storage, inventory) do
    case Menu.contents(menu, storage, inventory) do
      {:ok, _} -> if inventory.table_inputs == nil, do: :ok, else: {:error, :unsupported_click}
      error -> error
    end
  end

  # An active drag: any other click only resets it (vanilla consumes it).
  defp gesture(_menu, {storage, %{drag: drag} = inventory}, action, _address, _button)
       when drag != nil and action != :quick_craft,
       do: {:ok, {storage, Inventory.cancel_drag(inventory)}, []}

  defp gesture(menu, state, :quick_craft, address, button) when button in 0..11,
    do: quick_craft(menu, state, address, Bitwise.band(button, 3), Bitwise.bsr(button, 2))

  defp gesture(_menu, _state, :quick_craft, _address, _button), do: {:error, :unsupported_click}

  # The result of the open grid, of a cartography table, a loom or a stonecutter.
  defp gesture(menu, state, action, 0, button)
       when menu.kind in [:inventory, :table, :cartography, :loom, :stonecutter],
       do: result_gesture(menu, state, action, button)

  defp gesture(_menu, {storage, inventory}, action, -999, button)
       when action in [:pickup, :quick_move] and button in [0, 1] do
    case inventory.carried do
      nil ->
        {:ok, {storage, inventory}, []}

      stack ->
        count = if button == 0, do: stack.count, else: 1

        {:ok, {storage, %{inventory | carried: sized(stack, stack.count - count)}},
         [sized(stack, count)]}
    end
  end

  # Outside the slots nothing else happens (vanilla returns early).
  defp gesture(_menu, state, action, address, _button)
       when address in [-1, -999] and
              action in [:throw, :pickup, :quick_move, :swap, :clone, :pickup_all],
       do: {:ok, state, []}

  defp gesture(menu, {_, inventory} = state, :throw, address, button) when button in -128..127 do
    case if(inventory.carried == nil, do: get(state, address)) do
      nil ->
        {:ok, state, []}

      stack ->
        if Menu.may_pickup?(menu, address, stack, inventory.infinite_materials),
          do: throw_stack(state, address, stack, button),
          else: {:ok, state, []}
    end
  end

  defp gesture(menu, {_, inventory} = state, :pickup, address, button) when button in [0, 1] do
    present = get(state, address)

    cond do
      # A result slot's take crafts or pays out: not planned with a bundle.
      address in [0, {:cooking, 2}] and (special?(present) or special?(inventory.carried)) ->
        {:error, :unsupported_click}

      true ->
        case bundle_click(menu, state, address, present, inventory.carried, button) do
          {:handled, state} ->
            {:ok, state, []}

          {:pass, state} ->
            if Menu.may_pickup?(menu, address, present, inventory.infinite_materials),
              do: {:ok, pickup(menu, state, address, present, inventory.carried, button), []},
              else: {:ok, state, []}
        end
    end
  end

  defp gesture(menu, {_, inventory} = state, :quick_move, address, button)
       when button in [0, 1] do
    case get(state, address) do
      nil ->
        {:ok, state, []}

      stack ->
        if Menu.may_pickup?(menu, address, stack, inventory.infinite_materials),
          do: {:ok, quick_move(menu, state, address, stack), []},
          else: {:ok, state, []}
    end
  end

  defp gesture(menu, {_, inventory} = state, :swap, address, button)
       when button in 0..8 or button == 40 do
    target = if button == 40, do: 45, else: 36 + button
    source = get(state, address)
    other = get(state, target)

    cond do
      # Vanilla leaves a slot that does not take the hotbar's stack as it is,
      # or keeps what it may not give up.
      not Menu.may_place?(menu, address, other) or
          not Menu.may_pickup?(menu, address, source, inventory.infinite_materials) ->
        {:ok, state, []}

      # Of more than the slot takes only so many go in, and what was there
      # goes back to the player, or falls.
      not fits?(menu, address, other) ->
        limit = Menu.limit(menu, address, other)

        {storage, inventory} =
          state
          |> put(target, sized(other, other.count - limit))
          |> put(address, sized(other, limit))

        {inventory, left} = Inventory.return_stack(inventory, source)
        left = if inventory.infinite_materials, do: nil, else: left
        {:ok, {storage, inventory}, List.wrap(left)}

      # A stack larger than its item allows: not planned here.
      not fits?(menu, target, source) ->
        {:error, :unsupported_click}

      true ->
        {:ok, state |> put(address, other) |> put(target, source), []}
    end
  end

  defp gesture(_menu, {_, inventory} = state, :clone, address, _button) do
    source = get(state, address)

    if inventory.infinite_materials and inventory.carried == nil and source != nil,
      do: {:ok, cursor(state, sized(source, ItemStack.max_stack_size(source))), []},
      else: {:ok, state, []}
  end

  defp gesture(menu, state, :pickup_all, address, button) when button in [0, 1],
    do: {:ok, collect(menu, state, address, button), []}

  defp gesture(_menu, _state, _action, _address, _button), do: {:error, :unsupported_click}

  defp throw_stack(state, address, stack, button) do
    count = if button == 0, do: 1, else: stack.count
    {:ok, put(state, address, sized(stack, stack.count - count)), [sized(stack, count)]}
  end

  ## Pick up and put down

  defp pickup(menu, state, address, present, cursor, button) do
    cond do
      cursor == nil and present != nil ->
        count = if button == 0, do: present.count, else: div(present.count + 1, 2)

        state
        |> put(address, sized(present, present.count - count))
        |> cursor(sized(present, count))

      cursor != nil and present == nil and Menu.may_place?(menu, address, cursor) ->
        count = min(if(button == 0, do: cursor.count, else: 1), Menu.limit(menu, address, cursor))
        state |> put(address, sized(cursor, count)) |> cursor(sized(cursor, cursor.count - count))

      cursor != nil and present != nil and same?(cursor, present) and
          Menu.may_place?(menu, address, cursor) ->
        count =
          min(
            if(button == 0, do: cursor.count, else: 1),
            max(Menu.limit(menu, address, cursor) - present.count, 0)
          )

        state
        |> put(address, sized(present, present.count + count))
        |> cursor(sized(cursor, cursor.count - count))

      cursor != nil and present != nil and Menu.may_place?(menu, address, cursor) and
          fits?(menu, address, cursor) ->
        state |> put(address, cursor) |> cursor(present)

      # A slot that takes nothing (a result) gives its whole stack to a
      # matching cursor that can hold it (vanilla's `tryRemove`).
      cursor != nil and present != nil and not Menu.may_place?(menu, address, cursor) and
        same?(cursor, present) and
          cursor.count + present.count <= ItemStack.max_stack_size(cursor) ->
        state |> put(address, nil) |> cursor(sized(cursor, cursor.count + present.count))

      true ->
        state
    end
  end

  ## Bundles (VMC-004b9)

  # `tryItemClickBehaviourOverride`: the carried bundle's
  # `overrideStackedOnOther` first, then the clicked one's
  # `overrideOtherStackedOnMe`. Sounds are the client's own prediction.
  defp bundle_click(menu, state, address, present, carried, button) do
    cond do
      Bundle.bundle?(carried) and Bundle.contents(carried) != nil and
          ((button == 0 and present != nil) or (button == 1 and present == nil)) ->
        {:handled, carried_bundle(menu, state, address, present, carried, button)}

      Bundle.bundle?(present) ->
        clicked_bundle(menu, state, address, present, carried, button)

      true ->
        {:pass, state}
    end
  end

  # `Mutable.tryTransfer`: as much of the slot's stack as fits, through `safeTake`.
  defp carried_bundle(menu, state, address, present, carried, 0) do
    contents = Bundle.contents(carried)
    room = Bundle.room(contents, present)

    {state, taken} =
      if room > 0, do: safe_take(menu, state, address, present, room), else: {state, nil}

    {contents, _} = Bundle.insert(contents, taken)
    cursor(state, Bundle.put_contents(carried, contents))
  end

  # `removeOne` into the empty slot through `safeInsert`; what it refuses
  # goes back in front.
  defp carried_bundle(menu, state, address, nil, carried, 1) do
    case Bundle.remove_one(Bundle.contents(carried), nil) do
      {_, nil} ->
        state

      {contents, removed} ->
        placed =
          if Menu.may_place?(menu, address, removed),
            do: min(removed.count, Menu.limit(menu, address, removed)),
            else: 0

        {contents, _} = Bundle.insert(contents, sized(removed, removed.count - placed))

        state
        |> put(address, sized(removed, placed))
        |> cursor(Bundle.put_contents(carried, contents))
    end
  end

  defp clicked_bundle(menu, {_, inventory} = state, address, bundle, carried, button) do
    contents = Bundle.contents(bundle)
    selected = selection(inventory, address)

    cond do
      contents == nil or (button == 0 and carried == nil) or (button == 1 and carried != nil) ->
        {:pass, unselect(state, address)}

      not allow_modification?(menu, address, bundle, inventory) ->
        {:handled, state}

      button == 0 ->
        {contents, inserted} = Bundle.insert(contents, carried)

        {:handled,
         state
         |> put(address, Bundle.put_contents(bundle, contents))
         |> cursor(sized(carried, carried.count - inserted))}

      true ->
        case Bundle.remove_one(contents, selected) do
          {_, nil} ->
            {:handled, state}

          {contents, removed} ->
            {:handled,
             state
             |> put(address, Bundle.put_contents(bundle, contents))
             |> cursor(removed)
             |> unselect(address)}
        end
    end
  end

  # `Slot.tryRemove` then `onTake`: a slot that takes nothing back gives
  # only its whole stack.
  defp safe_take(menu, {_, inventory} = state, address, present, maximum) do
    cond do
      not Menu.may_pickup?(menu, address, present, inventory.infinite_materials) ->
        {state, nil}

      not allow_modification?(menu, address, present, inventory) and maximum < present.count ->
        {state, nil}

      true ->
        count = min(present.count, maximum)
        {put(state, address, sized(present, present.count - count)), sized(present, count)}
    end
  end

  defp allow_modification?(menu, address, stack, inventory),
    do:
      Menu.may_pickup?(menu, address, stack, inventory.infinite_materials) and
        Menu.may_place?(menu, address, stack)

  defp selection(%{bundle_selection: {address, index}}, address), do: index
  defp selection(_inventory, _address), do: nil

  defp unselect({storage, %{bundle_selection: {address, _}} = inventory}, address),
    do: {storage, %{inventory | bundle_selection: nil}}

  defp unselect(state, _address), do: state

  ## Shift-click

  defp quick_move(menu, {_, inventory} = state, address, stack) do
    {state, left} =
      menu
      |> Menu.routes(inventory, address, stack)
      |> Enum.reduce({state, stack.count}, fn targets, {state, left} ->
        {state, left} = transfer(menu, state, stack, left, targets, :merge)
        transfer(menu, state, stack, left, targets, :empty)
      end)

    put(state, address, sized(stack, left))
  end

  defp transfer(menu, state, stack, count, targets, mode) do
    Enum.reduce(targets, {state, count}, fn address, {state, left} ->
      present = get(state, address)

      matches =
        if mode == :merge,
          do: present != nil and same?(present, stack),
          else: present == nil

      if left > 0 and matches and Menu.may_place?(menu, address, stack) do
        existing = if present, do: present.count, else: 0
        moved = min(left, max(Menu.limit(menu, address, stack) - existing, 0))
        {put(state, address, sized(stack, existing + moved)), left - moved}
      else
        {state, left}
      end
    end)
  end

  ## Double-click collect

  defp collect(_menu, {_, %{carried: nil}} = state, _address, _button), do: state

  defp collect(menu, state, address, button) do
    if get(state, address) != nil do
      state
    else
      visible = collected(menu)
      targets = if button == 0, do: visible, else: Enum.reverse(visible)

      Enum.reduce([:partial, :all], state, fn pass, state ->
        Enum.reduce(targets, state, &collect_from(menu, &2, &1, pass))
      end)
    end
  end

  # Of the results, vanilla gathers a loom's alone.
  defp collected(%{kind: :loom} = menu) do
    {inputs, rest} = menu |> Menu.visible() |> Enum.split(3)
    inputs ++ [0 | rest]
  end

  defp collected(menu), do: Menu.visible(menu)

  defp collect_from(%{kind: :loom} = menu, {_, inventory} = state, 0, _pass) do
    cursor = inventory.carried
    result = offered(menu, inventory)

    if result != nil and same?(result, cursor) and
         cursor.count < ItemStack.max_stack_size(cursor) do
      {state, []} = consume_inputs(state, menu)
      cursor(state, sized(cursor, cursor.count + 1))
    else
      state
    end
  end

  defp collect_from(menu, {_, inventory} = state, address, pass) do
    cursor = inventory.carried
    present = get(state, address)
    maximum = ItemStack.max_stack_size(cursor)

    if present != nil and cursor.count < maximum and same?(present, cursor) and
         (pass == :all or present.count != ItemStack.max_stack_size(present)) and
         Menu.may_pickup?(menu, address, present, inventory.infinite_materials) do
      moved = min(present.count, maximum - cursor.count)

      # A slot that takes nothing gives its stack only whole (`safeTake`).
      if moved < present.count and not Menu.may_place?(menu, address, present),
        do: state,
        else:
          state
          |> put(address, sized(present, present.count - moved))
          |> cursor(sized(cursor, cursor.count + moved))
    else
      state
    end
  end

  ## Drag

  defp quick_craft(_menu, {storage, %{carried: nil} = inventory}, _, _, _),
    do: {:ok, {storage, Inventory.cancel_drag(inventory)}, []}

  defp quick_craft(_menu, {storage, %{infinite_materials: false} = inventory}, _, 0, 2),
    do: {:ok, {storage, Inventory.cancel_drag(inventory)}, []}

  defp quick_craft(_menu, {storage, %{drag: nil} = inventory}, _, 0, mode) do
    if mode != 2 and special?(inventory.carried),
      do: {:error, :unsupported_click},
      else: {:ok, {storage, %{inventory | drag: %{mode: mode, slots: MapSet.new()}}}, []}
  end

  defp quick_craft(menu, {storage, %{drag: drag} = inventory} = state, address, 1, _)
       when drag != nil do
    slots =
      if drag_target?(menu, state, address) and
           (drag.mode == 2 or inventory.carried.count > MapSet.size(drag.slots)),
         do: MapSet.put(drag.slots, address),
         else: drag.slots

    {:ok, {storage, %{inventory | drag: %{drag | slots: slots}}}, []}
  end

  defp quick_craft(menu, {storage, %{drag: drag} = inventory} = state, _, 2, _)
       when drag != nil do
    plain = {storage, Inventory.cancel_drag(inventory)}

    case Enum.sort(drag.slots) do
      # Vanilla gives one target to PICKUP with button 2: a no-op.
      [_address] when drag.mode == 2 ->
        {:ok, plain, []}

      [address] ->
        gesture(menu, plain, :pickup, address, drag.mode)

      addresses ->
        cursor = inventory.carried
        count = length(addresses)

        each =
          case drag.mode do
            0 -> div(cursor.count, max(count, 1))
            1 -> 1
            2 -> ItemStack.max_stack_size(cursor)
          end

        {next, left} =
          Enum.reduce(addresses, {plain, cursor.count}, fn address, {next, left} ->
            if drag_target?(menu, state, address) and (drag.mode == 2 or cursor.count >= count) do
              present = get(state, address)
              existing = if present, do: present.count, else: 0
              added = min(each, max(Menu.limit(menu, address, cursor) - existing, 0))
              {put(next, address, sized(cursor, existing + added)), left - added}
            else
              {next, left}
            end
          end)

        {:ok, cursor(next, sized(cursor, left)), []}
    end
  end

  defp quick_craft(_menu, {storage, inventory}, _, _, _),
    do: {:ok, {storage, Inventory.cancel_drag(inventory)}, []}

  defp drag_target?(_menu, _state, address) when address in [0, -1, -999, :none], do: false

  defp drag_target?(menu, {_, inventory} = state, address) do
    cursor = inventory.carried
    present = get(state, address)
    override = inventory.drag != nil and inventory.drag.mode == 2

    Menu.may_place?(menu, address, cursor) and (override or not special?(present)) and
      (present == nil or
         (same?(present, cursor) and present.count <= ItemStack.max_stack_size(cursor)))
  end

  ## Results made of inputs

  defp offered(%{kind: :cartography}, %{payments: {map, addition}}),
    do: Cartography.result(map, addition)

  # The choice stays while a banner and a dye are there.
  defp offered(%{kind: :loom, choice: choice}, %{payments: inputs}),
    do: Loom.result(choice, inputs)

  defp offered(%{kind: :stonecutter, choice: choice}, %{payments: {input}}),
    do: Stonecutter.result(choice, input)

  defp offered(_menu, inventory), do: Inventory.crafting_result(inventory)

  defp result_gesture(menu, {_, inventory} = state, :quick_move, button) when button in [0, 1] do
    case offered(menu, inventory) do
      nil -> {:ok, state, []}
      result -> quick_move_result(menu, state, result, 99, [])
    end
  end

  defp result_gesture(menu, {_, inventory} = state, :pickup, button) when button in [0, 1] do
    result = offered(menu, inventory)
    cursor = inventory.carried

    cond do
      Bundle.bundle?(cursor) and Bundle.contents(cursor) != nil and
          button == 0 == (result != nil) ->
        result_bundle(menu, state, result, cursor)

      result == nil ->
        {:ok, state, []}

      # `overrideOtherStackedOnMe`: a bundle in a slot that takes nothing.
      Bundle.bundle?(result) and Bundle.contents(result) != nil and button == 0 == (cursor != nil) ->
        {:ok, state, []}

      cursor == nil or
          (same?(cursor, result) and
             cursor.count + result.count <= ItemStack.max_stack_size(cursor)) ->
        {state, drops} = consume_inputs(state, menu)

        carried =
          if cursor,
            do: sized(cursor, cursor.count + result.count),
            else: MapItems.taken(result)

        {:ok, cursor(state, carried), drops}

      true ->
        {:ok, state, []}
    end
  end

  defp result_gesture(menu, {_, inventory} = state, :swap, button)
       when button in 0..8 or button == 40 do
    target = if button == 40, do: 45, else: 36 + button

    case {offered(menu, inventory), get(state, target)} do
      {%ItemStack{} = result, nil} ->
        {state, drops} = state |> put(target, MapItems.taken(result)) |> consume_inputs(menu)
        {:ok, state, drops}

      _ ->
        {:ok, state, []}
    end
  end

  defp result_gesture(menu, {_, inventory} = state, :throw, button) when button in -128..127 do
    case {inventory.carried, offered(menu, inventory), button} do
      {nil, %ItemStack{} = result, 1} ->
        drop_results(menu, state, result, @max_drops, [])

      {nil, %ItemStack{} = result, _} ->
        {state, drops} = consume_inputs(state, menu)
        {:ok, state, drops ++ [MapItems.taken(result)]}

      _ ->
        {:ok, state, []}
    end
  end

  defp result_gesture(menu, {_, inventory} = state, :clone, _button) do
    case {inventory.infinite_materials, inventory.carried, offered(menu, inventory)} do
      {true, nil, %ItemStack{} = result} ->
        copies = sized(MapItems.taken(result), ItemStack.max_stack_size(result))
        {:ok, cursor(state, copies), []}

      _ ->
        {:ok, state, []}
    end
  end

  defp result_gesture(menu, {_, inventory} = state, :pickup_all, button) when button in [0, 1] do
    if offered(menu, inventory) do
      {:ok, state, []}
    else
      {:ok, collect(menu, state, 0, button), []}
    end
  end

  defp result_gesture(_menu, _state, _action, _button), do: {:error, :unsupported_click}

  # A bundle on a result slot: it takes the whole result or nothing, and what
  # it would put down goes back into it.
  defp result_bundle(menu, state, nil, bundle),
    do: {:ok, carried_bundle(menu, state, 0, nil, bundle, 1), []}

  defp result_bundle(menu, state, result, bundle) do
    contents = Bundle.contents(bundle)

    if Bundle.room(contents, result) >= result.count do
      {state, drops} = consume_inputs(state, menu)
      {contents, _} = Bundle.insert(contents, MapItems.taken(result))
      {:ok, cursor(state, Bundle.put_contents(bundle, contents)), drops}
    else
      {:ok, state, []}
    end
  end

  @doc """
  Whether a click that threw `drops` goes on: all of a result is thrown out, and
  the inputs left still make it. One click throws no more than five stacks.
  """
  def again?(menu, before, inventory, %{action: :throw, button: 1, slot: slot}, [_ | _]) do
    with {:ok, 0} <- Menu.address(menu, slot),
         %ItemStack{} = result <- offered(menu, before),
         do: made?(offered(menu, inventory), result),
         else: (_ -> false)
  end

  def again?(_menu, _before, _inventory, _click, _drops), do: false

  defp drop_results(_menu, state, _, 0, drops), do: {:ok, state, drops}

  defp drop_results(menu, {_, inventory} = state, original, budget, drops) do
    result = offered(menu, inventory)

    if made?(result, original) do
      {next, remainders} = consume_inputs(state, menu)
      batch = remainders ++ [MapItems.taken(result)]

      if length(batch) <= budget,
        do: drop_results(menu, next, original, budget - length(batch), drops ++ batch),
        else: {:ok, state, drops}
    else
      {:ok, state, drops}
    end
  end

  defp quick_move_result(_menu, state, _, 0, drops), do: {:ok, state, drops}

  defp quick_move_result(menu, {_, inventory} = state, original, remaining, drops) do
    result = offered(menu, inventory)

    if made?(result, original) do
      if elem(settle(menu, state, result), 1) == result.count do
        {:ok, state, drops}
      else
        # Only now, with room for it, does a map become a new one.
        result = MapItems.taken(result)
        {next, left} = settle(menu, state, result)
        # What finds no room at a table with inputs of its own is gone.
        left = if menu.kind in [:cartography, :loom], do: 0, else: left
        {next, remainders} = consume_inputs(next, menu)
        batch = remainders ++ if(left > 0, do: [sized(result, left)], else: [])

        cond do
          length(drops) + length(batch) > @max_drops -> {:ok, state, drops}
          left > 0 -> {:ok, next, drops ++ batch}
          true -> quick_move_result(menu, next, original, remaining - 1, drops ++ batch)
        end
      end
    else
      {:ok, state, drops}
    end
  end

  # A gesture goes on while the inputs make the same item, whatever it carries.
  defp made?(result, original), do: result != nil and result.item_id == original.item_id

  # A result into the inventory, from its end: the state and what is left.
  defp settle(menu, state, result) do
    targets = Enum.to_list(44..9//-1)
    {next, left} = transfer(menu, state, result, result.count, targets, :merge)
    transfer(menu, next, result, left, targets, :empty)
  end

  # Taking a result uses one of every input; a remainder (a bucket) stays in
  # its input, or goes back to the inventory, or is dropped.
  defp consume_inputs({storage, %{payments: {map, addition}} = inventory}, %{kind: :cartography}) do
    one = &sized(&1, &1.count - 1)
    {{storage, %{inventory | payments: {one.(map), one.(addition)}}}, []}
  end

  # `LoomMenu`'s result slot: the pattern item stays.
  defp consume_inputs({storage, %{payments: {banner, dye, item}} = inventory}, %{kind: :loom}) do
    one = &sized(&1, &1.count - 1)
    {{storage, %{inventory | payments: {one.(banner), one.(dye), item}}}, []}
  end

  defp consume_inputs({storage, %{payments: {input}} = inventory}, %{kind: :stonecutter}),
    do: {{storage, %{inventory | payments: {sized(input, input.count - 1)}}}, []}

  defp consume_inputs({storage, inventory}, _menu) do
    inputs = if inventory.table_inputs, do: Enum.map(0..8, &{:table, &1}), else: 1..4

    remainders =
      inputs |> Enum.map(&Inventory.get(inventory, &1)) |> Valimc.Menus.Crafting.remainders()

    # `ResultSlot.onTake`: one of each input goes, and what a recipe leaves of
    # it takes its place, joins it or is given back.
    {inventory, drops} =
      Enum.zip_reduce(inputs, remainders, {inventory, []}, fn slot, left, {next, drops} ->
        case Inventory.get(next, slot) do
          nil ->
            {next, drops}

          stack ->
            remaining = sized(stack, stack.count - 1)
            next = Inventory.put(next, slot, remaining)

            case {left, remaining} do
              {nil, _} ->
                {next, drops}

              {remainder, nil} ->
                {Inventory.put(next, slot, remainder), drops}

              {remainder, _} ->
                if ItemStack.same_item?(remainder, remaining) do
                  grown = %{remaining | count: remaining.count + remainder.count}
                  {Inventory.put(next, slot, grown), drops}
                else
                  {next, overflow} = Inventory.return_stack(next, remainder)

                  if overflow && not inventory.infinite_materials,
                    do: {next, drops ++ [overflow]},
                    else: {next, drops}
                end
            end
        end
      end)

    {{storage, inventory}, drops}
  end

  ## State

  defp finish(storage, inventory, drops) do
    storage_bytes =
      if storage,
        do: Enum.reduce(Tuple.to_list(storage), 0, &(&2 + ItemStack.encoded_size(&1))),
        else: 0

    cond do
      storage_bytes > @max_bytes -> {:error, :storage_byte_limit}
      Inventory.encoded_size(inventory) > @max_bytes -> {:error, :inventory_byte_limit}
      true -> {:ok, storage, Inventory.advance(inventory), drops}
    end
  end

  defp get({storage, _}, {kind, index}) when kind in [:container, :cooking, :brewing],
    do: elem(storage, index)

  defp get({_, inventory}, address), do: Inventory.get(inventory, address)

  defp put({storage, inventory}, {kind, index}, stack)
       when kind in [:container, :cooking, :brewing],
       do: {put_elem(storage, index, stack), inventory}

  defp put({storage, inventory}, address, stack),
    do: {storage, Inventory.put(inventory, address, stack)}

  defp cursor({storage, inventory}, stack), do: {storage, %{inventory | carried: stack}}
  defp sized(_, count) when count <= 0, do: nil
  defp sized(stack, count), do: %{stack | count: count}
  defp same?(first, second), do: ItemStack.same_item?(first, second)
  defp fits?(_menu, _address, nil), do: true
  defp fits?(menu, address, stack), do: stack.count <= Menu.limit(menu, address, stack)
  defp special?(nil), do: false
  defp special?(stack), do: ItemTypes.item(stack.item_id)["inventory_click_override"] == true
end
