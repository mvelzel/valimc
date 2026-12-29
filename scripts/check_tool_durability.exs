alias Valimc.Living.Durability
alias Valimc.Protocol.{ItemStack, ItemTypes}

# The enchantment engine reads the living facts (VMC-037q).
Valimc.Entity.MobFacts.install!()
[path] = System.argv()
facts = path |> File.read!() |> JSON.decode!()

for row <- facts["cases"] do
  components = %{}

  components =
    if Map.has_key?(row, "level") do
      name = if row["stored"], do: "minecraft:stored_enchantments", else: "minecraft:enchantments"
      # Level 0 takes the enchantment away (`ItemEnchantments.Mutable.set`).
      levels = if row["level"] > 0, do: %{"minecraft:unbreaking" => row["level"]}, else: %{}
      Map.put(components, name, levels)
    else
      components
    end

  components =
    if Map.has_key?(row, "maximum"),
      do:
        Map.merge(components, %{
          "minecraft:max_damage" => row["maximum"],
          "minecraft:max_stack_size" => 1
        }),
      else: components

  components =
    if Map.has_key?(row, "initial_damage"),
      do: Map.put(components, "minecraft:damage", row["initial_damage"]),
      else: components

  components =
    if row["unbreakable"],
      do: Map.put(components, "minecraft:unbreakable", :unit),
      else: components

  removed = if row["removed"], do: MapSet.new([row["removed"]]), else: MapSet.new()

  stack =
    if row["item"] == ItemTypes.id("air"),
      do: nil,
      else: %ItemStack{item_id: row["item"], components: components, removed: removed}

  Process.put(:durability_draws, row["random"])

  # Unbreaking draws the case's numbers.
  wear = fn enchantments, item, cost ->
    floats = Enum.map(row["random"], &(&1 * 1.0))

    {:ok, {left, draws}} =
      Valimc.Native.enchant_wear_drawn(enchantments, item.item_id, cost, floats)

    Process.put(:durability_draws, Enum.drop(row["random"], draws))
    left
  end

  {next, broken} = Durability.mine(stack, row["state"], false, wear)

  count = if next, do: next.count, else: 0
  breaks = if broken, do: 1, else: 0

  damage = fn
    nil ->
      nil

    s ->
      if MapSet.member?(s.removed, "minecraft:damage"),
        do: nil,
        else:
          Map.get(
            s.components,
            "minecraft:damage",
            if(MapSet.member?(ItemTypes.defaults(s.item_id).present, "minecraft:damage"), do: 0)
          )
  end

  unless count == row["count"] and breaks == row["breaks"] and
           (count == 0 or damage.(next) == row["damage"]) and
           damage.(broken) == row["broken_damage"] and
           length(row["random"]) - length(Process.get(:durability_draws)) == row["draws"],
         do:
           raise(
             "Native mining durability differs #{inspect(row)} actual=#{inspect({next, broken, Process.get(:durability_draws)})}"
           )

  # Immunity must not sample randomness, including an already damaged/final-use tool.
  unless Durability.mine(stack, row["state"], true, fn _, _, _ -> raise "Immune RNG" end) ==
           {stack, nil},
         do: raise("Infinite-material mining changed the stack")
end

unless facts["item_declarations"] == Valimc.Protocol.ItemTypes.count() and
         facts["infinite_gates"] == 18,
       do: raise("Incomplete native durability controls")

IO.puts(
  "PASS: #{length(facts["cases"])} native stock mining durability callbacks and infinite-material controls."
)
