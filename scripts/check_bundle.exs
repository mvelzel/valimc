alias Valimc.Menus.{Bundle, Click, Inventory, Menu}
alias Valimc.Player.Bundles
alias Valimc.Protocol.{ItemStack, ItemTypes}

# Replays `BundleOracle`'s traces (VMC-004b9): bundle clicks through the click
# engine and whole bundle uses through `Bundles.drops?/1` and `Bundle.remove_one/2`.
[path] = System.argv()
facts = path |> File.read!() |> JSON.decode!()

unless facts["version"] == Valimc.Data.Version.minecraft() and
         facts["protocol"] == Valimc.Data.Version.protocol() and
         length(facts["cases"]) == 2128 and length(facts["uses"]) == 30,
       do: raise("Incomplete bundle traces")

defmodule BundleTrace do
  @moduledoc false
  # `[name, count, glint, contents]`, contents front first.
  def decode(nil), do: nil

  def decode([name, count, glint, contents]) do
    stack = ItemStack.new(name, count)

    components =
      if glint == nil,
        do: %{},
        else: %{"minecraft:enchantment_glint_override" => glint}

    components =
      if contents in [nil, []],
        do: components,
        else: Map.put(components, "minecraft:bundle_contents", Enum.map(contents, &decode/1))

    ItemStack.normalize(%{stack | components: components})
  end

  def encode(nil), do: nil

  def encode(stack) do
    contents =
      if ItemStack.has_component?(stack, "minecraft:bundle_contents"),
        do: Enum.map(Bundle.contents(stack), &encode/1)

    [
      ItemTypes.item(stack.item_id)["name"],
      stack.count,
      ItemStack.component(stack, "minecraft:enchantment_glint_override"),
      contents
    ]
  end
end

menu = Menu.chest(3)

for row <- facts["cases"] do
  {:ok, address} = Menu.address(menu, row["slot"])
  stack = BundleTrace.decode(row["before"])
  storage = List.duplicate(nil, 27) |> List.to_tuple()

  {storage, slots} =
    case address do
      {:container, index} -> {put_elem(storage, index, stack), %{}}
      slot -> {storage, if(stack, do: %{slot => stack}, else: %{})}
    end

  inventory =
    Enum.reduce(
      row["selections"],
      %Inventory{slots: slots, carried: BundleTrace.decode(row["cursor"])},
      &Inventory.select_bundle_item(&2, row["slot"], &1)
    )

  {:ok, storage, inventory, []} =
    Click.plan(menu, storage, inventory, :pickup, row["slot"], row["button"])

  after_stack =
    case address do
      {:container, index} -> elem(storage, index)
      slot -> Inventory.get(inventory, slot)
    end

  unless BundleTrace.encode(after_stack) == row["after"] and
           BundleTrace.encode(inventory.carried) == row["cursor_after"],
         do:
           raise(
             "Bundle click differs: #{inspect(Map.drop(row, ["sounds"]))}: " <>
               inspect({BundleTrace.encode(after_stack), BundleTrace.encode(inventory.carried)})
           )
end

for use <- facts["uses"] do
  bundle = BundleTrace.decode(use["bundle"])

  inventory =
    Enum.reduce(use["selections"], %Inventory{}, &Inventory.select_bundle_item(&2, 36, &1))

  selection = with {36, index} <- inventory.bundle_selection, do: index

  {contents, _, drops} =
    Enum.reduce(use["duration"]..1//-1, {Bundle.contents(bundle), selection, []}, fn
      remaining, {[_ | _] = contents, selection, drops} ->
        if Bundles.drops?(remaining) do
          {contents, removed} = Bundle.remove_one(contents, selection)
          {contents, nil, [[remaining, BundleTrace.encode(removed)] | drops]}
        else
          {contents, selection, drops}
        end

      _remaining, state ->
        state
    end)

  after_bundle = Bundle.put_contents(bundle, contents)

  unless use["duration"] == 200 and Enum.reverse(drops) == use["drops"] and
           BundleTrace.encode(after_bundle) == use["after"],
         do: raise("Bundle use differs: #{inspect(use)}: #{inspect(Enum.reverse(drops))}")
end

IO.puts(
  "PASS: #{length(facts["cases"])} bundle clicks and #{length(facts["uses"])} bundle uses match vanilla"
)
