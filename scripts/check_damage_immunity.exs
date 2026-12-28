alias Valimc.Living.{Armor, Damage}
alias Valimc.Menus.Inventory
alias Valimc.Protocol.ItemStack
# The enchantment engine reads the living facts (VMC-037q).
Valimc.Entity.MobFacts.install!()
[path] = System.argv()
facts = :json.decode(File.read!(path))

unless facts["version"] == Valimc.Data.Version.minecraft() and
         facts["data_version"] == Valimc.Data.Version.data_version() and
         facts["server_sha1"] == Valimc.Data.Version.server_sha1() and
         facts["enchantment_count"] == 43 and length(facts["sources"]) == 51,
       do: raise("Wrong native immunity reference")

for row <- facts["cases"] do
  stack = %ItemStack{
    item_id: row["item"],
    components: %{
      if(row["stored"], do: "minecraft:stored_enchantments", else: "minecraft:enchantments") => %{
        row["enchantment"] => row["level"]
      }
    }
  }

  inventory = %Inventory{slots: %{row["slot"] => stack}}

  actual =
    Enum.filter(facts["sources"], fn source ->
      Damage.enchantment_immune?(Armor.equipment(inventory), String.to_atom(source))
    end)

  unless actual == row["immune"],
    do: raise("Native enchantment immunity differs: #{inspect(row)}")
end

IO.puts(
  "PASS: #{length(facts["cases"])} native equipment immunity contexts / 51 sources, including explicit level zero and every nonempty stock feet item. Status/mode immunity excluded."
)
