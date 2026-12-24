# Every crafting recipe (`Valimc.Menus.Crafting`, VMC-033j) against vanilla's:
# what random grids make and leave behind, in a crafting grid and in a crafter,
# and what clicks on the result do to the grid, the inventory and the cursor.
#
#   mix run --no-start scripts/check_crafting.exs GRIDS.json CLICKS.json
alias Valimc.Blocks.Crafter
alias Valimc.Menus.{Click, Crafting, Inventory, Menu}
alias Valimc.Menus.Recipes.Rules
alias Valimc.Protocol.ItemStack

defmodule Maps do
  @moduledoc "Vanilla's side has maps 0 to 9; a new one counts on from 1000."
  @behaviour Valimc.Menus.MapItems
  def header(id) when id < 10, do: %{scale: rem(id, 5)}
  def header(_id), do: nil

  def scale(id) do
    if id < 10 do
      next = Process.get(:next_map, 1000)
      Process.put(:next_map, next + 1)
      next
    end
  end

  def lock(_id), do: nil
end

Valimc.Menus.MapItems.install!(Maps)
[grids, clicks] = System.argv()
read = fn path -> path |> File.read!() |> JSON.decode!() end

stack = fn
  "" ->
    nil

  hex ->
    {:ok, stack} = hex |> Base.decode16!(case: :lower) |> ItemStack.decode()
    stack
end

key = fn stack -> stack && {stack.count, ItemStack.identity_key(stack)} end
keys = fn stacks -> Enum.map(stacks, key) end

# The stacks of the cells within the filled rows and columns, as vanilla reads a grid.
trimmed = fn grid, values ->
  side = if length(grid) == 4, do: 2, else: 3
  %{width: width, height: height} = Rules.input(grid)
  filled = for {stack, i} <- Enum.with_index(grid), stack, do: {rem(i, side), div(i, side)}
  left = filled |> Enum.map(&elem(&1, 0)) |> Enum.min()
  top = filled |> Enum.map(&elem(&1, 1)) |> Enum.min()

  for y <- top..(top + height - 1),
      x <- left..(left + width - 1),
      do: Enum.at(values, y * side + x)
end

check = fn [hexes | expected] ->
  grid = Enum.map(hexes, stack)

  {name, result, left} =
    case expected do
      [name, "", _left] -> {name, nil, []}
      [name, result, left] -> {name, stack.(result), Enum.map(left, stack)}
      [] -> {nil, nil, []}
    end

  ours = Crafting.recipe(grid)

  same =
    case ours do
      :none ->
        result == nil

      {:ok, ^name, made} ->
        key.(made) == key.(result) and
          keys.(trimmed.(grid, Crafting.remainders(grid))) == keys.(left)

      _ ->
        false
    end

  unless same,
    do: raise("#{inspect(grid)} makes #{inspect(ours)}, not #{inspect({name, result, left})}")

  if length(grid) == 9 do
    # A map is a new one once the crafter gives it.
    Process.put(:next_map, 1000)
    result = Valimc.Menus.MapItems.taken(result)
    Process.put(:next_map, 1000)
    crafter = %{Crafter.new() | slots: List.to_tuple(grid)}

    same =
      case Crafter.craft(crafter) do
        {:ok, ^name, made, remainders, _entry} ->
          key.(made) == key.(result) and keys.(remainders) == keys.(Enum.reject(left, &is_nil/1))

        :none ->
          result == nil
      end

    unless same, do: raise("A crafter makes something else of #{inspect(grid)}")
  end

  if result, do: 1, else: 0
end

rows = read.(grids)

made =
  rows
  |> Task.async_stream(check, ordered: false, timeout: :infinity)
  |> Enum.reduce(0, fn {:ok, n}, sum -> sum + n end)

# ## Clicks

load = fn row, creative ->
  held =
    for {hex, index} <- Enum.with_index(row["inventory"]), hex != "", into: %{} do
      {cond do
         index < 9 -> 36 + index
         index == 40 -> 45
         true -> index
       end, stack.(hex)}
    end

  grid = Enum.map(row["grid"], stack)
  inventory = %{Inventory.new(creative) | slots: held, carried: stack.(row["carried"])}

  if length(grid) == 9,
    do: %{inventory | table_inputs: List.to_tuple(grid)},
    else:
      Enum.reduce(Enum.with_index(grid, 1), inventory, fn {s, i}, i2 ->
        Inventory.put(i2, i, s)
      end)
end

seen = fn inventory ->
  {Map.new(inventory.slots, fn {at, stack} -> {at, key.(stack)} end),
   keys.(Inventory.grid(inventory)), key.(inventory.carried)}
end

# A gesture that throws much out goes on in steps, as the player's session does.
click = fn click, inventory, action, button, drops ->
  {:ok, nil, next, batch} =
    Click.plan(Menu.crafting(inventory), nil, inventory, action, 0, button)

  drops = drops ++ batch
  before = Inventory.crafting_result(inventory)
  now = Inventory.crafting_result(next)

  if batch != [] and (action == :quick_move or (action == :throw and button == 1)) and
       now != nil and before != nil and now.item_id == before.item_id,
     do: click.(click, next, action, button, drops),
     else: {next, drops}
end

clicked = fn row ->
  Process.put(:next_map, 1000)
  inventory = load.(row, row["creative"])
  action = String.to_existing_atom(row["action"])
  {next, drops} = click.(click, inventory, action, row["button"], [])
  expected = load.(row["after"], row["creative"])
  dropped = Enum.map(row["after"]["dropped"], stack)

  # A shift click on a larger map without room for it makes vanilla draw the
  # map all the same, and leaves that one as the result (VMC-033j).
  wasted =
    action == :quick_move and drops == [] and seen.(next) == seen.(inventory) and
      match?(
        %{components: %{"minecraft:map_post_processing" => _}},
        Inventory.crafting_result(next)
      )

  made = fn stack -> if wasted, do: nil, else: key.(stack) end
  ours = {seen.(next), keys.(drops), made.(Inventory.crafting_result(next))}
  theirs = {seen.(expected), keys.(dropped), made.(stack.(row["after"]["result"]))}

  if ours != theirs do
    {{own, _, _} = now, _, _} = ours
    {{others, _, _} = then, _, _} = theirs

    raise(
      "#{action} #{row["button"]} (creative: #{row["creative"]}, cursor: #{inspect(inventory.carried)}) on " <>
        "#{inspect(Enum.reject(Inventory.grid(inventory), &is_nil/1))} gives other slots " <>
        "#{inspect({Map.to_list(own) -- Map.to_list(others), Map.to_list(others) -- Map.to_list(own)})}, " <>
        "or grid and cursor #{inspect({Tuple.delete_at(now, 0), Tuple.delete_at(then, 0)})}, " <>
        "or drops and result #{inspect({Tuple.delete_at(ours, 0), Tuple.delete_at(theirs, 0)})}"
    )
  end
end

traces = read.(clicks)
traces |> Task.async_stream(clicked, timeout: :infinity) |> Stream.run()

IO.puts(
  "PASS: #{length(rows)} grids, #{made} of which make something, in a grid and a crafter, " <>
    "and #{length(traces)} clicks on a result, as vanilla has them."
)
