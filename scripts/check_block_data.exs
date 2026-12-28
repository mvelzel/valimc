# VMC-005d: block items with data as `BlockDataOracle cases` places, picks and copies them.
alias Valimc.Blocks.{BlockData, BlockEntityTypes, Sign}
alias Valimc.Data.{Blocks, NBT}
alias Valimc.Protocol.{ItemData, ItemStack, ItemTypes}
alias Valimc.Storage.Anvil.BlockEntity

[path] = System.argv()
raw = JSON.decode!(File.read!(path))
true = raw["version"] == Valimc.Data.Version.minecraft()
position = {-6, 70, 11}

tag = fn hex ->
  {:ok, tag} = NBT.decode(Base.decode16!(hex, case: :lower), NBT.disk_limits())
  tag
end

stack = fn tag ->
  case ItemData.stack(tag) do
    {:ok, stack} -> ItemStack.normalize(stack)
    error -> raise "unreadable stack #{inspect(tag)}: #{inspect(error)}"
  end
end

same = fn kind, row, want, got ->
  if want != got,
    do:
      raise(
        "#{kind} mismatch: #{row["snbt"]} (operator #{row["operator"]})\n" <>
          "want #{inspect(want, limit: :infinity)}\ngot  #{inspect(got, limit: :infinity)}"
      )
end

# What ValiMC holds of a compound: an owned entry, a sign, or the fields that
# are not the type's defaults.
held = fn {:compound, fields} = compound, state ->
  type = BlockEntityTypes.type_name(BlockEntityTypes.type_id(state))

  if Sign.sign?(state) do
    Sign.read(compound)
  else
    owned = Valimc.Blocks.block_entity(state) != nil
    fields = if owned, do: Map.delete(fields, "components"), else: fields

    case BlockEntity.convert({:compound, fields}, state) do
      {:ok, ^position, {:preserved, _}} ->
        fields
        |> Map.reject(fn {name, value} ->
          name in ~w(x y z id keepPacked) or value in [{:compound, %{}}, {:list, {:end, []}}] or
            value in [{:int, 0}, {:short, 0}] or
            (owned and name not in ~w(Items item CustomName lock LootTable LootTableSeed sherds))
        end)

      {:ok, ^position, held} ->
        {type, held}
    end
  end
end

for row <- raw["cases"] do
  placed = stack.(tag.(row["item"]))
  block = placed.item_id |> Valimc.Protocol.Data.item_block() |> Blocks.block_id()
  state = BlockData.placed_state(placed, Blocks.default_state(Blocks.name(block)))
  same.("state", row, row["state"], state)
  type = BlockEntityTypes.type_name(BlockEntityTypes.type_id(state))
  saved = tag.(row["saved"])
  {x, y, z} = position

  blank =
    {:compound, %{"id" => {:string, type}, "x" => {:int, x}, "y" => {:int, y}, "z" => {:int, z}}}

  made = BlockData.compound(placed, state, position, row["operator"])
  # A block whose item says nothing starts as any other of its kind.
  made = made || if(type == "minecraft:brewing_stand", do: saved, else: blank)
  same.("saved", row, held.(saved, state), held.(made, state))

  item = fn components ->
    name = ItemTypes.item(placed.item_id)["name"]
    stack.({:compound, %{"id" => {:string, name}, "components" => {:compound, components}}})
  end

  {:compound, collected} = tag.(row["components"])
  same.("components", row, item.(collected), item.(BlockData.components(type, saved)))
  same.("picked", row, stack.(tag.(row["picked"])), BlockData.picked(state, saved, false))
  same.("full", row, stack.(tag.(row["full"])), BlockData.picked(state, saved, true))
end

IO.puts("PASS: #{length(raw["cases"])} block items with data")
