alias Valimc.Living.{Armor, DamageSource}
alias Valimc.Menus.Inventory
alias Valimc.Protocol.{ItemStack, Packets}

# The enchantment engine reads the living facts (VMC-037q).
Valimc.Entity.MobFacts.install!()
[facts_path, cases_path] = System.argv()
facts = facts_path |> File.read!() |> JSON.decode!()

# How long armor lasts follows its tag; the cases below ask the engine for it.
kept = if Valimc.Data.Tags.current() == Valimc.Data.Tags.vanilla(), do: [], else: ["unbreaking"]
pinned = JSON.decode!(File.read!("priv/protocol/item_armor_wear.json"))

unless Map.drop(facts, kept) == Map.drop(pinned, kept),
  do: raise("Pinned native armor-wear facts differ")

for {slot, event} <- facts["break_events"] do
  slot = Map.fetch!(%{"5" => :head, "6" => :chest, "7" => :legs, "8" => :feet}, slot)

  unless Armor.break_event(slot) == event,
    do: raise("Native armor-break event differs")
end

for {source, exhaustion} <- facts["exhaustion"] do
  unless DamageSource.exhaustion(String.to_existing_atom(source)) == exhaustion,
    do: raise("Native environmental damage exhaustion differs")
end

cases = cases_path |> File.read!() |> JSON.decode!()

for c <- cases do
  components = %{}

  components =
    if c["maximum"],
      do:
        Map.merge(components, %{
          "minecraft:max_stack_size" => 1,
          "minecraft:max_damage" => c["maximum"]
        }),
      else: components

  components =
    if Map.has_key?(c, "initial_damage"),
      do: Map.put(components, "minecraft:damage", c["initial_damage"]),
      else: components

  components =
    if c["unbreakable"], do: Map.put(components, "minecraft:unbreakable", :unit), else: components

  components =
    if c["level"],
      do:
        Map.put(
          components,
          if(c["stored"], do: "minecraft:stored_enchantments", else: "minecraft:enchantments"),
          %{"minecraft:unbreaking" => c["level"]}
        ),
      else: components

  removed = if c["removed"], do: MapSet.new([c["removed"]]), else: MapSet.new()
  stack = %ItemStack{item_id: c["item"], components: components, removed: removed}
  Process.put(:wear_draws, 0)

  # Unbreaking draws the case's number for each point.
  wear = fn enchantments, item, cost ->
    floats = List.duplicate(c["random"] * 1.0, cost)

    {:ok, {left, draws}} =
      Valimc.Native.enchant_wear_drawn(enchantments, item.item_id, cost, floats)

    Process.put(:wear_draws, draws)
    left
  end

  before = %Inventory{slots: %{c["slot"] => stack}}

  {:ok, equipment, broken} =
    Armor.wear(
      Armor.equipment(before),
      String.to_existing_atom(c["source"]),
      c["amount"],
      false,
      wear
    )

  inventory = Armor.put_equipment(before, equipment)

  actual = Inventory.get(inventory, c["slot"])

  actual_damage =
    if actual,
      do:
        Map.get(
          actual.components,
          "minecraft:damage",
          if(
            MapSet.member?(
              Valimc.Protocol.ItemTypes.defaults(actual.item_id).present,
              "minecraft:damage"
            ) and not MapSet.member?(actual.removed, "minecraft:damage"),
            do: 0
          )
        )

  # Native get(component) returns null on a stack after shrink-to-empty.
  broken_damage =
    case broken do
      [] -> nil
      [{_, stack}] -> stack.components["minecraft:damage"]
    end

  unless if(actual, do: actual.count, else: 0) == c["count"] and actual_damage == c["damage"] and
           length(broken) == c["breaks"] and broken_damage == c["broken_damage"] and
           Process.get(:wear_draws) == c["draws"],
         do:
           raise(
             "Native armor wear differs #{inspect({c, actual, broken, Process.get(:wear_draws)})}"
           )
end

IO.puts(
  "PASS: #{length(cases)} native environmental armor-wear cases, exact draws, break payloads and pinned facts."
)
