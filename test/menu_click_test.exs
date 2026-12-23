defmodule Valimc.MenuClickTest do
  # Vanilla's click results are compared by the chest_click, cooking_click,
  # table_menu_click and player_crafting stages; these are the refusals and the
  # menu descriptions they rely on.
  use ExUnit.Case, async: true
  alias Valimc.Blocks.CookingBlocks
  alias Valimc.Menus.{Inventory, Menu, Click}
  alias Valimc.Protocol.ItemStack

  defp furnace do
    {:ok, block} = CookingBlocks.placement(:furnace, 0.0)
    Menu.cooking(block)
  end

  test "each menu addresses only its own slots and contents" do
    assert Menu.address(Menu.chest(3), 26) == {:ok, {:container, 26}}
    assert Menu.address(Menu.chest(3), 27) == {:ok, 9}
    assert Menu.address(Menu.chest(3), 63) == {:error, :invalid_menu_slot}
    assert Menu.address(Menu.table(), 1) == {:ok, {:table, 0}}
    assert Menu.address(Menu.table(), 45) == {:ok, 44}
    assert Menu.address(furnace(), 2) == {:ok, {:cooking, 2}}
    assert Menu.address(furnace(), 39) == {:error, :invalid_menu_slot}

    for slot <- [-2, 46, 1.5, nil],
        do: assert(Menu.address(Menu.inventory(), slot) == {:error, :invalid_menu_slot})

    assert Menu.contents(Menu.chest(3), {}, %Inventory{}) == {:error, :invalid_menu_contents}

    assert Click.plan(Menu.table(), nil, Inventory.new(), :pickup, 1, 0) ==
             {:error, :table_not_open}

    table_open = %Inventory{table_inputs: Tuple.duplicate(nil, 9)}

    assert Click.plan(furnace(), {nil, nil, nil}, table_open, :pickup, 0, 0) ==
             {:error, :unsupported_click}
  end

  test "a bundle on a result slot and too large a stack are refused whole, a swap past a slot's limit splits" do
    storage = Tuple.duplicate(ItemStack.new("bedrock", 64), 27)
    inventory = %Inventory{slots: %{36 => ItemStack.new("diamond", 3)}}
    bundle = put_elem(storage, 0, ItemStack.new("bundle"))

    # A plain left click picks a bundle up (VMC-004b9); a result slot still refuses one.
    assert {:ok, _, %{carried: %ItemStack{count: 1}}, []} =
             Click.plan(Menu.chest(3), bundle, inventory, :pickup, 0, 0)

    assert Click.plan(
             furnace(),
             {nil, nil, ItemStack.new("iron_ingot")},
             %{inventory | carried: ItemStack.new("bundle")},
             :pickup,
             2,
             0
           ) ==
             {:error, :unsupported_click}

    oversized = put_elem(storage, 0, ItemStack.new("diamond_sword", 2))

    assert Click.plan(Menu.chest(3), oversized, inventory, :swap, 0, 0) ==
             {:error, :unsupported_click}

    # Of skulls only one goes on the head; what was there goes back, or falls.
    worn = %Inventory{
      slots: %{5 => ItemStack.new("iron_helmet"), 36 => ItemStack.new("skeleton_skull", 3)}
    }

    assert {:ok, nil, next, []} = Click.plan(Menu.inventory(), nil, worn, :swap, 5, 0)
    assert %{5 => %{count: 1}, 36 => %{count: 2}, 37 => helmet} = next.slots
    assert helmet == worn.slots[5]
    full = for slot <- Enum.concat(9..35, 37..44), into: worn.slots, do: {slot, elem(storage, 0)}

    assert {:ok, nil, next, [^helmet]} =
             Click.plan(Menu.inventory(), nil, %{worn | slots: full}, :swap, 5, 0)

    assert next.slots[36].count == 2

    # A shift-click into a full chest leaves both sides exact.
    assert {:ok, ^storage, next, []} =
             Click.plan(Menu.chest(3), storage, inventory, :quick_move, 54, 0)

    assert next.slots == inventory.slots
  end

  test "copying a book leaves the written ones in the grid" do
    content = %{
      "title" => %{"raw" => "Title", "filtered" => nil},
      "author" => "Somebody",
      "generation" => 0,
      "pages" => [],
      "resolved" => true
    }

    books = %{
      ItemStack.new("written_book", 3)
      | components: %{"minecraft:written_book_content" => content}
    }

    blank = ItemStack.new("writable_book")
    # The player's own grid: slots 1 to 4.
    inventory = %Inventory{slots: %{1 => blank, 2 => books, 4 => blank}}

    assert {:ok, nil, taken, []} =
             Click.plan(Menu.inventory(), nil, inventory, :pickup, 0, 0)

    assert %{count: 2, components: %{"minecraft:written_book_content" => copy}} = taken.carried
    assert copy == %{content | "generation" => 1}

    assert taken.slots |> Map.take([1, 2, 4]) |> Map.reject(&(elem(&1, 1) == nil)) == %{
             2 => books
           }
  end
end
