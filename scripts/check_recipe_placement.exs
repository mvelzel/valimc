# Clicks on recipes of the book (`Valimc.Menus.RecipePlacement`, VMC-033i)
# against vanilla's menus: after every placement the same slots, stacks thrown
# out and ghost. Items are tried in the order vanilla's hashes had them in.
#
#   mix run --no-start scripts/check_recipe_placement.exs PLACEMENTS.json
alias Valimc.Menus.{Inventory, RecipePlacement, Recipes}
alias Valimc.Protocol.ItemStack

[path] = System.argv()
cases = path |> File.read!() |> JSON.decode!()

stack = fn
  "" ->
    nil

  hex ->
    {:ok, stack} = hex |> Base.decode16!(case: :lower) |> ItemStack.decode()
    stack
end

# Vanilla's inventory index as the slot ValiMC has it in.
slot = fn
  index when index < 9 -> 36 + index
  40 -> 45
  index -> index
end

key = fn stack -> stack && {stack.count, ItemStack.identity_key(stack)} end

load = fn row, menu, inventory ->
  slots =
    for {index, hex} <- row["inventory"],
        into: %{},
        do: {index |> String.to_integer() |> slot.(), stack.(hex)}

  cells = Enum.map(row["grid"], stack)
  inventory = %{inventory | slots: slots}

  case menu do
    :inventory ->
      own = for {cell, i} <- Enum.with_index(cells, 1), cell, into: slots, do: {i, cell}
      {nil, %{inventory | slots: own}}

    :table ->
      {nil, %{inventory | table_inputs: List.to_tuple(cells)}}

    :cooking ->
      {List.to_tuple(cells), inventory}
  end
end

seen = fn {slots, inventory} ->
  {slots && slots |> Tuple.to_list() |> Enum.map(key),
   Map.new(inventory.slots, fn {at, stack} -> {at, key.(stack)} end),
   inventory |> Inventory.table_contents() |> Enum.map(key)}
end

steps =
  cases
  |> Task.async_stream(
    fn row ->
      menu =
        case row["menu"] do
          "inventory" -> :inventory
          "table" -> :table
          _ -> :cooking
        end

      inventory = %{Inventory.new(row["creative"]) | selected: row["selected"]}

      Enum.reduce(row["steps"], load.(row, menu, inventory), fn step, {slots, inventory} ->
        recipe = Recipes.get(step["recipe"])

        {kind, slots, inventory, drops} =
          case RecipePlacement.plan(
                 menu,
                 slots,
                 inventory,
                 recipe,
                 step["all"],
                 row["creative"],
                 step["order"]
               ) do
            :unchanged -> {:unchanged, slots, inventory, []}
            planned -> planned
          end

        expected = load.(step, menu, inventory)

        same =
          kind == :ghost == step["ghost"] and
            seen.({slots, inventory}) == seen.(expected) and
            Enum.map(drops, key) == Enum.map(step["dropped"], &key.(stack.(&1)))

        unless same,
          do:
            raise(
              "#{row["menu"]}: #{step["recipe"]} (all: #{step["all"]}, creative: " <>
                "#{row["creative"]}) gives #{inspect({kind, seen.({slots, inventory}), drops})}, " <>
                "not #{inspect({step["ghost"], seen.(expected), step["dropped"]})}"
            )

        {slots, inventory}
      end)

      length(row["steps"])
    end,
    ordered: false,
    timeout: :infinity
  )
  |> Enum.reduce(0, fn {:ok, count}, sum -> sum + count end)

IO.puts("PASS: #{steps} clicks on recipes in #{length(cases)} menus, as vanilla places them.")
