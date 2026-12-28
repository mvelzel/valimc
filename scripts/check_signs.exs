# VMC-051a: stored signs, uses, edits and placed items against `SignOracle cases`.
alias Valimc.Blocks.Sign
alias Valimc.Data.NBT
alias Valimc.Protocol.{ItemData, ItemStack, SignUpdate}

[path] = System.argv()
raw = JSON.decode!(File.read!(path))
true = raw["version"] == Valimc.Data.Version.minecraft()
position = {-6, 70, 11}

tag = fn hex ->
  {:ok, tag} = NBT.decode(Base.decode16!(hex, case: :lower), NBT.disk_limits())
  tag
end

fail = fn kind, row, want, got ->
  raise "#{kind} mismatch: #{inspect(Map.drop(row, ["tag", "saved"]), limit: :infinity)}\n" <>
          "want #{inspect(want, limit: :infinity)}\ngot  #{inspect(got, limit: :infinity)}"
end

same = fn kind, row, want, got -> if want != got, do: fail.(kind, row, want, got) end

states = for state <- 0..(Valimc.Data.Blocks.state_count() - 1), Sign.sign?(state), do: state
same.("states", %{}, Enum.sort(raw["states"]), states)

for row <- raw["loads"] do
  sign = Sign.read(tag.(row["tag"]))
  same.("load", row, tag.(row["saved"]), Sign.write(sign, position, row["state"]))
end

sounds = fn name -> [["sound", name, 1.0, 1.0, true]] end

for row <- raw["uses"] do
  block = row["state"]
  sign = Sign.read(tag.(row["tag"]))
  side = Sign.facing(block, position, {row["x"], row["z"]})

  use = %{
    held:
      row["item"] &&
        ItemStack.new(String.replace_prefix(row["item"], "minecraft:", ""), row["count"]),
    hand: String.to_existing_atom(row["hand"]),
    side: side,
    face: row["face"],
    builds: row["build"],
    editing: row["editor"] == "other"
  }

  used = Sign.use(block, sign, use)
  clicks = if used == :pass or used == :edit, do: [], else: Sign.clicks(sign[side])

  {result, sign, consumed, opened, events} =
    case used do
      {:applied, sign, effect} ->
        wax = if effect == :wax, do: [["level_event", 3003, 0]], else: []
        {["success"], sign, 1, nil, wax ++ sounds.(Sign.sound(effect, block))}

      :waxed ->
        {["success_server"], sign, 0, nil, sounds.(Sign.sound(:waxed, block))}

      :clicked ->
        {["success_server"], sign, 0, nil, []}

      :edit ->
        {["success_server"], sign, 0, Atom.to_string(side), []}

      :pass ->
        {["pass", "try_empty"], sign, 0, nil, []}
    end

  {x, y, z} = position

  ran =
    if sign.op,
      do:
        for(
          click <- clicks,
          not match?({:dialog, _}, click),
          do:
            case click do
              {:command, text} ->
                [text, x + 0.5, y + 0.5, z + 0.5, 0.0, 0.0, true, false, true]

              :custom ->
                "custom"
            end
        ),
      else: []

  want =
    {tag.(row["saved"]), (row["count"] || 0) - row["left"], row["opened"], row["events"],
     row["ran"], row["dialogs"], row["overlay"] != nil}

  got =
    {Sign.write(sign, position, block), if(row["creative"], do: 0, else: consumed), opened,
     events, ran, if(sign.op, do: Enum.count(clicks, &match?({:dialog, _}, &1)), else: 0),
     clicks != [] and not sign.op}

  if row["result"] not in result, do: fail.("use", row, row["result"], {result, side})
  same.("use", row, want, got)

  editor = if opened, do: "self", else: row["editor"]
  same.("editor", row, row["editor_after"], editor)
end

for row <- raw["edits"] do
  case SignUpdate.decode(Base.decode16!(row["payload"], case: :lower)) do
    {:ok, update} ->
      same.("edit", row, row["lines"], update.lines)
      same.("edit position", row, position, update.position)
      sign = Sign.read(tag.(row["tag"]))
      written = row["editor"] == "self" and not sign.waxed

      sign =
        if written,
          do: Map.update!(sign, update.side, &Sign.edited(&1, update.lines)),
          else: sign

      same.("edited", row, tag.(row["saved"]), Sign.write(sign, position, row["state"]))
      same.("editor", row, row["editor_after"], if(written, do: nil, else: row["editor"]))

    {:error, _} ->
      same.("edit", row, row["accepted"], false)
  end
end

for row <- raw["items"] do
  {:ok, stack} = ItemData.stack(tag.(row["item"]))
  sign = Sign.from_item(stack, row["operator"])
  opened = if not sign.waxed and Sign.editable?(sign.front), do: "front"
  same.("item", row, tag.(row["saved"]), Sign.write(sign, position, row["state"]))
  same.("item editor", row, row["opened"], opened)
end

IO.puts(
  "PASS: " <>
    Enum.map_join(~w(states loads uses edits items), ", ", &"#{length(raw[&1])} #{&1}")
)
