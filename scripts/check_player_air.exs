alias Valimc.Living.{Air, Armor}
alias Valimc.Menus.Inventory
alias Valimc.Protocol.ItemStack
# The enchantment engine reads the living facts (VMC-037q).
Valimc.Entity.MobFacts.install!()
[path] = System.argv()
data = path |> File.read!() |> JSON.decode!()
unless data["maximum"] == Air.maximum(), do: raise("Native air maximum changed")

# An eye under water is submerged in every state but these.
unless data["bubble_states"] ==
         Enum.reject(0..(Valimc.Data.BlockFacts.count() - 1), &Air.submerged?(true, &1)),
       do: raise("Native bubble-column states changed")

for c <- data["cases"] do
  unless Air.decrease(c["air"], c["oxygen"], c["draw"]) == c["decrease"] and
           Air.increase(c["air"]) == c["increase"] and
           Air.drowning?(c["air"]) == c["drowning"],
         do: raise("Native air primitive differs #{inspect(c)}")
end

for c <- data["equipment"] do
  component = if c["stored"], do: "minecraft:stored_enchantments", else: "minecraft:enchantments"

  stack = %{
    ItemStack.new("stone")
    | components: %{component => %{c["enchantment"] => c["level"]}}
  }

  inventory = %Inventory{slots: %{c["slot"] => stack}}

  unless Armor.oxygen_bonus(Armor.equipment(inventory)) == c["oxygen"],
    do: raise("Native oxygen equipment differs #{inspect(c)}")
end

IO.puts(
  "PASS: #{length(data["cases"])} native air primitives and #{length(data["equipment"])} oxygen equipment cases."
)
