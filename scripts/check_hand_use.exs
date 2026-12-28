# VMC-005e: uses of cakes, candle cakes, flower pots, cauldrons, redstone ore
# and copper golem statues (VMC-043m2) against `HandUseOracle cases`: whether the use ended, the block, the
# hand's stack, what the inventory gained, the sound, statistics and the
# slice eaten, from `HandUse.use/3` and the inventory rules the session uses.
alias Valimc.Blocks.HandUse
alias Valimc.Data.{Blocks, PotionTypes}
alias Valimc.Menus.Inventory
alias Valimc.Player.Buckets
alias Valimc.Protocol.{ItemStack, ItemTypes, PotionContents}

[path] = System.argv()
raw = JSON.decode!(File.read!(path))
true = raw["version"] == Valimc.Data.Version.minecraft()

stack = fn
  nil ->
    nil

  [name, count, potion, dyed, layers] ->
    components =
      Enum.reject(
        [
          potion &&
            {"minecraft:potion_contents",
             %{PotionContents.empty() | potion: PotionTypes.id(potion)}},
          dyed && {"minecraft:dyed_color", 0x336699},
          layers > 0 &&
            {"minecraft:banner_patterns",
             List.duplicate(%{"pattern" => "minecraft:stripe_top", "color" => "white"}, layers)}
        ],
        &(&1 in [nil, false])
      )

    %{ItemStack.new(name, count) | components: Map.new(components)}
end

show = fn
  nil ->
    nil

  %{components: held} = stack ->
    potion = held["minecraft:potion_contents"]

    [
      ItemTypes.item(stack.item_id)["name"],
      stack.count,
      potion && potion.potion,
      Map.has_key?(held, "minecraft:dyed_color"),
      length(held["minecraft:banner_patterns"] || [])
    ]
end

known = fn
  nil ->
    nil

  [name, count, potion, dyed, layers] ->
    [name, count, potion && PotionTypes.id(potion), dyed, layers]
end

for row <- raw["cases"] do
  held = stack.(row["held"])
  hand = String.to_existing_atom(row["hand"])
  slot = if hand == :main, do: 36, else: 45

  bag = %{Inventory.new() | selected: 0, infinite_materials: row["creative"], slots: %{}}
  bag = if held, do: Inventory.put(bag, slot, held), else: bag

  use =
    HandUse.use(row["state"], held, %{
      hand: hand,
      hungry: row["can_eat"],
      submerged: row["submerged"]
    })

  quiet = %{
    to: row["state"],
    hand: :keep,
    stats: [],
    sound: nil,
    eat: false,
    spill: false,
    golem: false
  }

  {ended, use} =
    case use do
      :pass -> {false, quiet}
      :consume -> {true, quiet}
      use -> {not use.pass, use}
    end

  after_use =
    case use.hand do
      kept when kept in [:keep, :wear] -> bag
      :one when bag.infinite_materials -> bag
      :one -> Inventory.put(bag, slot, if(held.count > 1, do: %{held | count: held.count - 1}))
      {:fill, new} when bag.infinite_materials -> Buckets.filled(bag, hand, held, new)
      {kind, new} when kind in [:fill, :wash] -> elem(Buckets.captured(bag, hand, held, new), 0)
      {:become, new} -> Inventory.put(bag, slot, new)
      {:give, new} -> elem(Inventory.return_stack(bag, new), 0)
    end

  # What came into the bag beside the hand; the emptied hand may take it.
  {after_hand, gained} =
    case {use.hand, Map.delete(after_use.slots, slot) |> Map.values()} do
      {{:give, new}, _} -> {held, new}
      {_, []} -> {Inventory.get(after_use, slot), nil}
      {_, [new]} -> {Inventory.get(after_use, slot), new}
    end

  stats =
    Enum.map(use.stats, fn
      {:used, id} when id == held.item_id -> "used"
      name -> "minecraft:#{name}"
    end)

  got =
    {ended, use.to, use.sound, Enum.sort(stats), show.(after_hand), show.(gained), use.eat,
     use.spill, use.golem}

  # A full player (only a creative one gets there) eats without its food rising.
  expected =
    {row["ended"], row["to"], row["sound"], Enum.sort(row["stats"]), known.(row["after"]),
     known.(row["gained"]), row["eaten"] or "minecraft:eat_cake_slice" in row["stats"],
     row["spilled"], row["woken"]}

  if got != expected,
    do:
      raise(
        "#{inspect(Blocks.name(Blocks.block_id(row["state"])))} mismatch: #{inspect(row)}\ngot #{inspect(got)}"
      )
end

IO.puts("PASS: #{length(raw["cases"])} uses of cakes, pots, cauldrons, ore and statues")
