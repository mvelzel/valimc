alias Valimc.Menus.{Click, Crafting, Inventory, Loom, Menu}
alias Valimc.Protocol.{ItemStack, ItemTypes}

# Replays `LoomOracle` (VMC-051f1): clicks and buttons of a loom through the
# click engine and `Valimc.Menus.Loom`, and grids of banners and shields.
[path] = System.argv()
facts = path |> File.read!() |> JSON.decode!()

unless facts["version"] == Valimc.Data.Version.minecraft() and
         facts["protocol"] == Valimc.Data.Version.protocol() and
         length(facts["traces"]) == 400 and length(facts["crafts"]) == 3000,
       do: raise("Incomplete loom traces")

defmodule LoomTrace do
  @moduledoc false
  @glint "minecraft:enchantment_glint_override"
  @patterns "minecraft:banner_patterns"
  @base "minecraft:base_color"

  # `[name, count, glint, layers, base colour, components taken off]`.
  def decode(nil), do: nil

  def decode([name, count, glint, layers, base, removed]) do
    layers =
      layers && for [pattern, colour] <- layers, do: %{"pattern" => pattern, "color" => colour}

    components =
      for {key, value} <- [{@glint, glint}, {@patterns, layers}, {@base, base}],
          value != nil,
          into: %{},
          do: {key, value}

    ItemStack.normalize(%{
      ItemStack.new(name, count)
      | components: components,
        removed: MapSet.new(removed)
    })
  end

  def encode(nil), do: nil

  def encode(stack) do
    stack = ItemStack.normalize(stack)
    layers = stack.components[@patterns]

    [
      ItemTypes.item(stack.item_id)["name"],
      stack.count,
      stack.components[@glint],
      layers && Enum.map(layers, &[&1["pattern"], &1["color"]]),
      stack.components[@base],
      Enum.sort(stack.removed)
    ]
  end

  def step([action, slot, button | _], choice, inventory) do
    if action == "button" do
      case Loom.choose(choice, inventory.payments, slot) do
        {:ok, choice} -> {choice, inventory, []}
        :error -> {choice, inventory, []}
      end
    else
      action = String.to_existing_atom(action)

      before = inventory.payments

      {inventory, drops} = click(Menu.loom(choice), inventory, action, slot, button)

      choice =
        if Loom.looks?(%{action: action, slot: slot}, before, inventory.payments),
          do: Loom.slots_changed(choice, inventory.payments),
          else: choice

      {choice, inventory, drops}
    end
  end

  # All of a result thrown out goes on in steps, as in the player's session.
  defp click(menu, inventory, action, slot, button) do
    {:ok, nil, next, drops} = Click.plan(menu, nil, inventory, action, slot, button)

    if Click.again?(menu, inventory, next, %{action: action, slot: slot, button: button}, drops) do
      {last, more} = click(menu, next, action, slot, button)
      {last, drops ++ more}
    else
      {next, drops}
    end
  end

  def shown({index, patterns} = choice, inventory, drops) do
    {a, b, c} = inventory.payments

    [index, length(patterns)] ++
      Enum.map([a, b, c, Loom.result(choice, inventory.payments), inventory.carried], &encode/1) ++
      [Enum.map(drops, &encode/1)]
  end
end

vanilla = Valimc.Data.Tags.current() == Valimc.Data.Tags.vanilla()

for {item, patterns} <- facts["offers"] do
  stack = if item != "minecraft:air", do: ItemStack.new(item, 1)
  inputs = {ItemStack.new("white_banner", 1), ItemStack.new("red_dye", 1), stack}
  {_, offered} = Loom.slots_changed(Loom.fresh(), inputs)

  # Under other tags an item may offer patterns and not go in.
  refused = vanilla and stack != nil and not Loom.may_place?(2, stack)

  if offered != patterns or refused,
    do: raise("#{item} offers #{inspect(offered)}, not #{inspect(patterns)}")
end

for {trace, seed} <- Enum.with_index(facts["traces"]) do
  slots =
    for {row, index} <- Enum.with_index(trace["before"]),
        row != nil,
        into: %{},
        do: {index + 9, LoomTrace.decode(row)}

  [banner, dye] = Enum.map(trace["inputs"], &LoomTrace.decode/1)
  choice = if banner, do: Loom.slots_changed(Loom.fresh(), {banner, dye, nil}), else: Loom.fresh()
  start = {choice, %Inventory{slots: slots, payments: {banner, dye, nil}}}

  {_, inventory} =
    for {row, number} <- Enum.with_index(trace["steps"]), reduce: start do
      {choice, inventory} ->
        {choice, inventory, drops} = LoomTrace.step(row, choice, inventory)
        shown = LoomTrace.shown(choice, inventory, drops)

        if shown != Enum.drop(row, 3),
          do:
            raise(
              "Loom trace #{seed} differs at step #{number}: #{inspect(row)}, not #{inspect(shown)}"
            )

        {choice, inventory}
    end

  after_slots = for slot <- 9..44, do: LoomTrace.encode(Inventory.get(inventory, slot))

  if after_slots != trace["after"] or
       LoomTrace.encode(Inventory.get(inventory, 45)) != trace["offhand"],
     do: raise("Loom trace #{seed} ends with another inventory: #{inspect(after_slots)}")
end

for row <- facts["crafts"] do
  grid = Enum.map(row["grid"], &LoomTrace.decode/1)

  made =
    case Crafting.recipe(grid) do
      {:ok, name, result} ->
        left = Enum.map(Crafting.remainders(grid), &LoomTrace.encode/1)
        {name, LoomTrace.encode(result), left}

      _ ->
        {nil, nil, nil}
    end

  if made != {row["recipe"], row["result"], row["left"]},
    do: raise("Another craft: #{inspect(row)}, not #{inspect(made)}")
end

IO.puts(
  "PASS: #{length(facts["traces"])} loom traces, #{map_size(facts["offers"])} pattern sets " <>
    "and #{length(facts["crafts"])} grids of banners and shields"
)
