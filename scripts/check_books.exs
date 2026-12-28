# VMC-051b: item text, stored books, edits, resolved books and crafting grids against `BookOracle cases`.
alias Valimc.Commands.{ComponentResolver, Source}
alias Valimc.Data.NBT
alias Valimc.Menus.Crafting
alias Valimc.Protocol.{Books, EditBook, ItemData, ItemStack}
alias Valimc.Text.{Codec, Error}

[path] = System.argv()
raw = JSON.decode!(File.read!(path))
true = raw["version"] == Valimc.Data.Version.minecraft()

bytes = fn hex -> Base.decode16!(hex, case: :lower) end

tag = fn hex ->
  {:ok, tag} = NBT.decode(bytes.(hex), NBT.disk_limits())
  tag
end

stack = fn
  nil ->
    nil

  hex ->
    case ItemStack.decode(bytes.(hex)) do
      {:ok, stack} -> stack
      other -> raise "vanilla's stack does not decode: #{inspect(other)}"
    end
end

same = fn kind, row, want, got ->
  if want != got do
    raise "#{kind} mismatch: #{inspect(Map.drop(row, ["tag", "payload"]), limit: 40, printable_limit: 1500)}\n" <>
            "want #{inspect(want, limit: 60, printable_limit: 600)}\n" <>
            "got  #{inspect(got, limit: 60, printable_limit: 600)}"
  end
end

# The same item with the same meaning, as many of them.
equal = fn a, b -> ItemStack.same_item?(a, b) and (a && a.count) == (b && b.count) end

for row <- raw["texts"] do
  text = tag.(row["tag"])

  case Codec.canonical(text) do
    {:ok, saved} ->
      same.("text", row, row["accepted"], true)
      same.("saved text", row, tag.(row["saved"]), saved)
      same.("text length", row, row["length"], Codec.json_length(saved))
      same.("item text", row, true, Codec.valid?(text))

    {:error, message} ->
      same.("text (#{message})", row, row["accepted"], false)
  end
end

for [a, b, equal?] <- raw["pairs"] do
  got = Codec.identity_key(tag.(a)) == Codec.identity_key(tag.(b))
  same.("pair", %{"a" => tag.(a), "b" => tag.(b)}, equal?, got)
end

for row <- raw["books"] do
  case ItemData.stack(tag.(row["tag"])) do
    {:ok, book} ->
      same.("book", row, row["accepted"], true)

      if not equal.(stack.(row["stack"]), book),
        do: same.("book", row, stack.(row["stack"]), book)

    other ->
      same.("book (#{inspect(other)})", row, row["accepted"], false)
  end
end

for row <- raw["edits"] do
  before = stack.(row["stack"])

  case EditBook.decode(bytes.(row["payload"])) do
    {:ok, edit} ->
      same.("edit", row, row["accepted"], true)

      same.(
        "slot",
        row,
        row["slot"],
        if(edit.slot > 0x7FFFFFFF, do: edit.slot - 0x100000000, else: edit.slot)
      )

      if row["after"] do
        got =
          cond do
            not Books.writable?(before) -> before
            edit.title -> Books.sign(before, edit.title, "Self", edit.pages)
            true -> Books.write(before, edit.pages)
          end

        want = stack.(row["after"])
        if not equal.(want, got), do: same.("edited book", row, want, got)
        # What a patch keeps is the same too.
        same.(
          "edited patch",
          row,
          want && Map.keys(want.components),
          got && Map.keys(got.components)
        )

        same.("edited patch", row, want && want.removed, got && got.removed)
      end

    {:error, _} ->
      same.("edit", row, row["accepted"], false)
  end
end

source = %Source{
  level: 2,
  name: "Lectern",
  position: {0.0, 0.0, 0.0},
  rotation: {0.0, 0.0},
  dimension: :overworld
}

resolve = fn text -> Error.catching(fn -> ComponentResolver.resolve(text, source) end) end

for row <- raw["resolved"] do
  before = stack.(row["stack"])
  got = if Books.unresolved?(before), do: Books.resolve(before, resolve), else: before
  want = stack.(row["after"])
  if not equal.(want, got), do: same.("resolved", row, want, got)
end

for row <- raw["grids"] do
  cells = Enum.map(row["cells"], stack)

  case Crafting.result(cells) do
    {:ok, result} ->
      if row["result"] == nil, do: same.("grid", row, nil, result)
      want = stack.(row["result"])
      if not equal.(want, result), do: same.("grid", row, want, result)
      left = Crafting.remainders(cells)
      wanted = Enum.map(row["left"], stack)

      if not (Enum.zip(wanted, left) |> Enum.all?(fn {a, b} -> equal.(a, b) end)),
        do: same.("left", row, wanted, left)

    :none ->
      same.("grid", row, row["result"], nil)
  end
end

accepted = Enum.count(raw["texts"], & &1["accepted"])

IO.puts(
  "PASS: #{length(raw["texts"])} texts (#{accepted} accepted), #{length(raw["pairs"])} pairs, " <>
    "#{length(raw["books"])} books, #{length(raw["edits"])} edits, " <>
    "#{length(raw["resolved"])} resolved books and #{length(raw["grids"])} grids match vanilla."
)
