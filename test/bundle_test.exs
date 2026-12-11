defmodule Valimc.BundleTest do
  use ExUnit.Case, async: true

  alias Valimc.Menus.{Bundle, Click, Inventory, Menu}
  alias Valimc.Player.Bundles
  alias Valimc.Protocol.ItemStack

  defp bundle(contents, name \\ "minecraft:bundle"),
    do: Bundle.put_contents(ItemStack.new(name), contents)

  test "weights: an item weighs one over its stack size, a bundle a sixteenth plus its contents" do
    assert Bundle.weight([ItemStack.new("minecraft:dirt", 16)]) == {1, 4}
    assert Bundle.weight([ItemStack.new("minecraft:ender_pearl", 4)]) == {1, 4}
    assert Bundle.weight([ItemStack.new("minecraft:diamond_sword")]) == {1, 1}

    inner = bundle([ItemStack.new("minecraft:dirt", 32)])
    assert Bundle.weight([inner]) == {9, 16}
    assert Bundle.weight([bundle([])]) == {1, 16}

    hive = ItemStack.new("minecraft:beehive")
    assert Bundle.weight([hive]) == {1, 64}

    bees = %{hive | components: %{"minecraft:bees" => [:a_bee]}}
    assert Bundle.weight([bees]) == {1, 1}
  end

  test "room, insertion order and merging, removal by selection" do
    contents = [ItemStack.new("minecraft:stone", 32)]
    assert Bundle.room(contents, ItemStack.new("minecraft:dirt")) == 32
    assert Bundle.room(contents, ItemStack.new("minecraft:ender_pearl")) == 8
    assert Bundle.room(contents, ItemStack.new("minecraft:diamond_sword")) == 0
    assert Bundle.room([], ItemStack.new("minecraft:shulker_box")) == 0

    {contents, 10} = Bundle.insert(contents, ItemStack.new("minecraft:dirt", 10))
    assert Enum.map(contents, & &1.count) == [10, 32]

    # An equal stack merges and moves to the front, up to the weight left.
    {contents, 22} = Bundle.insert(contents, ItemStack.new("minecraft:stone", 40))

    assert Enum.map(contents, &{&1.item_id, &1.count}) ==
             [
               {ItemStack.new("minecraft:stone").item_id, 54},
               {ItemStack.new("minecraft:dirt").item_id, 10}
             ]

    assert {[_], %ItemStack{count: 10}} = Bundle.remove_one(contents, 1)
    assert {[_], %ItemStack{count: 54}} = Bundle.remove_one(contents, 7)
    assert {[], nil} = Bundle.remove_one([], 0)
  end

  test "the selection toggles per slot and a click on the bundle uses it once" do
    inventory = Inventory.select_bundle_item(%Inventory{}, 36, 1)
    assert inventory.bundle_selection == {36, 1}
    assert Inventory.select_bundle_item(inventory, 36, 1).bundle_selection == nil
    assert Inventory.select_bundle_item(inventory, 36, -1).bundle_selection == nil

    held = bundle([ItemStack.new("minecraft:dirt", 3), ItemStack.new("minecraft:egg", 2)])
    inventory = %{inventory | slots: %{36 => held}}

    {:ok, nil, inventory, []} = Click.plan(Menu.inventory(), nil, inventory, :pickup, 36, 1)
    assert inventory.carried == ItemStack.new("minecraft:egg", 2)
    assert inventory.bundle_selection == nil
    assert [%ItemStack{count: 3}] = Bundle.contents(inventory.slots[36])

    # The carried eggs go back in front with a left click on the bundle.
    {:ok, nil, inventory, []} = Click.plan(Menu.inventory(), nil, inventory, :pickup, 36, 0)
    assert inventory.carried == nil
    assert [%ItemStack{count: 2}, %ItemStack{count: 3}] = Bundle.contents(inventory.slots[36])
  end

  test "a carried bundle scoops a slot and empties into an empty one" do
    inventory = %Inventory{
      slots: %{9 => ItemStack.new("minecraft:dirt", 64)},
      carried: bundle([ItemStack.new("minecraft:stone", 48)])
    }

    {:ok, nil, inventory, []} = Click.plan(Menu.inventory(), nil, inventory, :pickup, 9, 0)
    assert inventory.slots[9] == ItemStack.new("minecraft:dirt", 48)
    assert [%ItemStack{count: 16}, %ItemStack{count: 48}] = Bundle.contents(inventory.carried)

    {:ok, nil, inventory, []} = Click.plan(Menu.inventory(), nil, inventory, :pickup, 10, 1)
    assert inventory.slots[10] == ItemStack.new("minecraft:dirt", 16)
    assert [%ItemStack{count: 48}] = Bundle.contents(inventory.carried)
  end

  test "a bundle on the crafting result is refused, not planned" do
    inventory = %Inventory{carried: bundle([]), slots: %{1 => ItemStack.new("minecraft:oak_log")}}

    assert {:error, :unsupported_click} =
             Click.plan(Menu.inventory(), nil, inventory, :pickup, 0, 0)
  end

  test "a use drops one at once, then every second tick after ten" do
    ticks = Enum.filter(200..1//-1, &Bundles.drops?/1)
    assert Enum.take(ticks, 3) == [200, 188, 186]
    assert length(ticks) == 95
  end
end
