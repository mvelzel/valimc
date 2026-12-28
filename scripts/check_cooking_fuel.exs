[path] = System.argv()
raw = JSON.decode!(File.read!(path))
alias Valimc.Blocks.CookingFuel
alias Valimc.Protocol.ItemStack

true =
  raw["version"] == Valimc.Data.Version.minecraft() and
    raw["data_version"] == Valimc.Data.Version.data_version() and
    raw["server_sha1"] == Valimc.Data.Version.server_sha1()

true = length(raw["callbacks"]) == 48 * Valimc.Protocol.ItemTypes.count()

for row <- raw["callbacks"] do
  stack =
    if row["item"] == 0 do
      nil
    else
      %ItemStack{
        item_id: row["item"],
        removed:
          if(row["removed"], do: MapSet.new(["minecraft:cooking_fuel"]), else: MapSet.new())
      }
    end

  {:ok, result} = CookingFuel.resolve(stack, row["state"])
  true = result.burn_ticks == row["burn"] and result.speed_multiplier == row["speed"]
end

IO.puts(
  "PASS: all 79,584 actual native stock/removed cooking-fuel callbacks over 1,658 items and24 furnace states; consumption/cooking/menu/XP remain unadmitted."
)
