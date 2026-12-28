# VMC-032c6b: chiseled bookshelf and shelf hit slots, uses, hotbar swaps and
# comparator outputs against `ShelfOracle cases`.
alias Valimc.Blocks.{ChiseledBookshelf, Redstone, Shelf, SlotHit}
alias Valimc.Data.Float32
alias Valimc.Protocol.ItemStack

[path] = System.argv()
raw = JSON.decode!(File.read!(path))
true = raw["version"] == Valimc.Data.Version.minecraft()

stack = fn
  nil ->
    nil

  ["minecraft:" <> name, count, cost] ->
    stack = ItemStack.new(name, count)
    if cost == 0, do: stack, else: %{stack | components: %{"minecraft:repair_cost" => cost}}
end

stacks = fn list -> list |> Enum.map(stack) |> List.to_tuple() end
# The client sends the click as floats.
cursor = fn [x, y, z] -> {Float32.round(x), Float32.round(y), Float32.round(z)} end

hand = fn
  "main" -> :main
  "off" -> :off
end

fail = fn kind, row, got -> raise "#{kind} mismatch: #{inspect(row)}\ngot #{inspect(got)}" end

left = fn
  held, true -> held
  %{count: 1}, false -> nil
  held, false -> %{held | count: held.count - 1}
end

sound = fn name -> [["sound", name, 0, 0, 0, 1.0, 1.0]] end

for row <- raw["hits"] do
  at = cursor.(row["cursor"])

  got =
    {SlotHit.slot(row["face"], at, row["facing"], 2, 3),
     SlotHit.slot(row["face"], at, row["facing"], 1, 3)}

  if got != {row["bookshelf"], row["shelf"]}, do: fail.("hit", row, got)
end

for row <- raw["bookshelves"] do
  state = row["state"]
  slots = stacks.(row["slots"])
  held = stack.(row["held"])
  slot = ChiseledBookshelf.hit(state, row["face"], cursor.(row["cursor"]))

  {result, after_slots, last, held_after, given, events} =
    case ChiseledBookshelf.use(state, slot, held, hand.(row["hand"])) do
      {:insert, book} ->
        {"item:success", put_elem(slots, slot, book), slot, left.(held, row["creative"]), nil,
         sound.(ChiseledBookshelf.sound(:insert, book))}

      :take ->
        book = elem(slots, slot)

        {"without_item:success", put_elem(slots, slot, nil), slot, held, book,
         sound.(ChiseledBookshelf.sound(:pickup, book))}

      :consume ->
        {"without_item:consume", slots, row["last"], held, nil, []}

      :pass ->
        {:pass, slots, row["last"], held, nil, []}
    end

  vanilla_result =
    if row["result"] in ["item:pass", "without_item:pass", "item:try_empty"],
      do: :pass,
      else: row["result"]

  got = %{
    result: result,
    slots: after_slots,
    state: ChiseledBookshelf.with_slots(state, after_slots),
    last: last,
    held: held_after,
    given: given,
    events: events
  }

  expected = %{
    result: vanilla_result,
    slots: stacks.(row["slots_after"]),
    state: row["state_after"],
    last: row["last_after"],
    held: stack.(row["held_after"]),
    given: stack.(row["given"]),
    events: row["events"]
  }

  if got != expected, do: fail.("bookshelf", row, got)
end

for row <- raw["shelves"] do
  state = row["state"]
  slots = stacks.(row["slots"])
  held = stack.(row["held"])
  slot = Shelf.hit(state, row["face"], cursor.(row["cursor"]))

  {result, after_slots, selected, events} =
    with :main <- hand.(row["hand"]),
         true <- slot != nil,
         {:swap, next, hand_stack, name} <- Shelf.swap(slots, slot, held, row["creative"]) do
      {"item:success_server", next, hand_stack, sound.(name)}
    else
      _ -> {"item:pass", slots, if(row["hand"] == "main", do: nil), []}
    end

  got = {result, after_slots, events}
  expected = {row["result"], stacks.(row["slots_after"]), row["events"]}
  if got != expected, do: fail.("shelf", row, got)

  if result != "item:pass" and selected != stack.(row["selected_after"]),
    do: fail.("shelf hand", row, selected)
end

right = %{"north" => {-1, 0}, "east" => {0, -1}, "south" => {1, 0}, "west" => {0, 1}}

for row <- raw["chains"] do
  {rx, rz} = right[row["facing"]]

  cells =
    Map.new(row["layout"], fn %{"offset" => n} = cell ->
      {{rx * n, 64, rz * n}, cell}
    end)

  block_at = fn position -> get_in(cells, [position, "state"]) || 0 end
  chain = Shelf.chain({0, 64, 0}, block_at.({0, 64, 0}), block_at)
  shelves = Enum.map(chain, &stacks.(cells[&1]["slots"]))
  hotbar = stacks.(row["hotbar"])
  {after_shelves, after_hotbar, moved} = Shelf.swap_hotbar(shelves, hotbar)

  got =
    if moved,
      do:
        {"item:success_server", after_shelves, after_hotbar,
         sound.("minecraft:block.shelf.multi_swap")},
      else: {"item:consume", shelves, hotbar, []}

  expected =
    {row["result"], Enum.map(row["layout_after"], stacks), stacks.(row["hotbar_after"]),
     row["events"]}

  if got != expected, do: fail.("chain", row, got)
end

steps = %{"north" => {0, -1}, "south" => {0, 1}, "west" => {-1, 0}, "east" => {1, 0}}

for row <- raw["signals"] do
  entry = %{kind: :shelf, slots: stacks.(row["slots"]), align: false}

  for {side, value} <- row["signals"] do
    got = if Shelf.behind?(row["state"], steps[side]), do: Redstone.entry_signal(entry), else: 0
    if got != value, do: fail.("shelf signal #{side}", row, got)
  end

  book = %{kind: :chiseled_bookshelf, slots: Tuple.duplicate(nil, 6), last: row["last"]}
  got = Redstone.entry_signal(book)
  if got != row["bookshelf_signal"], do: fail.("bookshelf signal", row, got)
end

IO.puts(
  "PASS: #{length(raw["hits"])} hits, #{length(raw["bookshelves"])} bookshelf uses, " <>
    "#{length(raw["shelves"])} shelf uses, #{length(raw["chains"])} chain swaps, " <>
    "#{length(raw["signals"])} signals"
)
