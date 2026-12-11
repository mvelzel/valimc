# Crafter menu clicks (VMC-032c6e) against vanilla's `CrafterMenu`: pickups,
# shift-clicks and number swaps with disabled slots (`CrafterSlot.mayPlace`),
# which no click changes; the window type is vanilla's.
alias Valimc.Menus.{Click, Inventory, Menu}
alias Valimc.Blocks.Crafter
alias Valimc.Protocol.ItemStack
[path] = System.argv()
facts = path |> File.read!() |> JSON.decode!()
{:ok, type} = Menu.type(Menu.crafter(0))

unless type == facts["menu_type"],
  do: raise("Crafter window type #{type}, vanilla #{facts["menu_type"]}")

stack = fn
  nil -> nil
  [id, count, _maximum] -> %ItemStack{item_id: id, count: count}
end

normal = fn
  nil -> nil
  %ItemStack{} = s -> [s.item_id, s.count, ItemStack.max_stack_size(s)]
end

accepted =
  Enum.reduce(facts["cases"], 0, fn row, accepted ->
    slots =
      for {item, slot} <- Enum.with_index(Enum.map(row["player"], stack)),
          item != nil,
          into: %{},
          do: {slot, item}

    inventory = %Inventory{
      slots: slots,
      carried: stack.(row["cursor"]),
      infinite_materials: row["creative"]
    }

    crafter =
      Enum.reduce(row["disabled"], Crafter.new(), &Crafter.set_slot_state(&2, &1, false))

    unless row["disabled_after"] == row["disabled"],
      do: raise("A click changed vanilla's disabled slots: #{inspect(row)}")

    storage = row["before"] |> Enum.map(stack) |> List.to_tuple()
    action = Map.fetch!(%{0 => :pickup, 1 => :quick_move, 2 => :swap}, row["action"])

    result =
      Click.plan(
        Menu.crafter(crafter.disabled),
        storage,
        inventory,
        action,
        row["slot"],
        row["button"]
      )

    {:ok, after_storage, after_inventory, []} = result

    unless Enum.map(Tuple.to_list(after_storage), normal) == row["after"] and
             Enum.map(Inventory.contents(after_inventory), normal) == row["player_after"] and
             normal.(after_inventory.carried) == row["cursor_after"] and row["drops"] == [],
           do: raise("Crafter click differs: #{inspect(row)} ACTUAL #{inspect(result)}")

    accepted + 1
  end)

IO.puts("PASS: #{accepted} crafter menu click plans equal vanilla's, disabled slots refusing.")
