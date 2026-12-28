# VMC-032c6c: lectern uses, menu buttons, page pulses and comparator outputs
# against `LecternOracle cases`.
alias Valimc.Blocks.{Lectern, Redstone}
alias Valimc.Data.Blocks
alias Valimc.Protocol.ItemStack

[path] = System.argv()
raw = JSON.decode!(File.read!(path))
true = raw["version"] == Valimc.Data.Version.minecraft()

# A book as the oracle describes it: its item, count, content and pages.
stack = fn
  nil ->
    nil

  ["minecraft:" <> name, count, kind, pages] ->
    stack = ItemStack.new(name, count)
    content = %{"pages" => List.duplicate(%{"raw" => "page"}, pages)}

    case kind do
      "none" ->
        stack

      "removed" ->
        %{
          stack
          | removed:
              MapSet.new(["minecraft:writable_book_content", "minecraft:written_book_content"])
        }

      "writable" ->
        %{stack | components: %{"minecraft:writable_book_content" => content}}

      "written" ->
        %{stack | components: %{"minecraft:written_book_content" => content}}
    end
end

hand = fn
  "main" -> :main
  "off" -> :off
end

fail = fn kind, row, got -> raise "#{kind} mismatch: #{inspect(row)}\ngot #{inspect(got)}" end

one = fn [item, _count, kind, pages] -> [item, 1, kind, pages] end

left = fn
  held, true -> held
  [_, 1, _, _], false -> nil
  [item, count, kind, pages], false -> [item, count - 1, kind, pages]
end

powered = fn state ->
  Blocks.state("lectern", Map.put(Map.new(Blocks.properties(state)), "powered", "true"))
end

for row <- raw["uses"] do
  state = row["state"]
  held = row["held"]
  book = row["book"]

  {results, expected} =
    case Lectern.use(state, stack.(held), hand.(row["hand"])) do
      :open ->
        {["without_item:success"], {true, book, 0, state, held, []}}

      # A placed book opens at 0 (`setBook`).
      :place ->
        {["item:success"],
         {false, one.(held), 0, Lectern.with_book(state, true), left.(held, row["creative"]),
          [["sound", "minecraft:item.book.put", 1.0, 1.0]]}}

      :consume ->
        {["without_item:consume"], {false, book, 0, state, held, []}}

      # The off hand's `TRY_WITH_EMPTY_HAND` reaches no `useWithoutItem`.
      :pass ->
        {["item:pass", "item:try_empty"], {false, book, 0, state, held, []}}
    end

  got =
    {row["opened"], row["book_after"], row["page_after"], row["state_after"], row["held_after"],
     row["events"]}

  if row["result"] not in results or got != expected, do: fail.("use", row, {results, expected})
end

for row <- raw["buttons"] do
  book = stack.(row["book"])
  state = row["state"]
  page = row["page"]

  expected =
    case Lectern.button(row["button"], page, Lectern.pages(book)) do
      {:page, ^page} ->
        {true, page, row["book"], nil, state, []}

      {:page, next} ->
        {true, next, row["book"], nil, powered.(state), [["tick", 2], ["level_event", 1043, 0]]}

      :take ->
        if row["may_build"],
          do: {true, 0, nil, row["book"], Lectern.with_book(state, false), []},
          else: {false, page, row["book"], nil, state, []}

      :invalid ->
        {false, page, row["book"], nil, state, []}
    end

  got =
    {row["accepted"], row["page_after"], row["book_after"], row["given"], row["state_after"],
     row["events"]}

  if got != expected, do: fail.("button", row, expected)
end

for row <- raw["signals"] do
  entry = %{kind: :lectern, slots: {stack.(row["book"])}, page: row["page"]}
  got = if row["has_book"], do: Redstone.entry_signal(entry), else: 0
  if got != row["signal"], do: fail.("signal", row, got)
end

IO.puts(
  "PASS: #{length(raw["uses"])} uses, #{length(raw["buttons"])} buttons, " <>
    "#{length(raw["signals"])} signals"
)
