defmodule Valimc.CartographyTest do
  @moduledoc "The cartography table's menu (VMC-051d2, `CartographyTableMenu`)."
  use ExUnit.Case, async: true
  alias Valimc.Menus.{Cartography, Click, Inventory, MapItems, Menu}
  alias Valimc.Protocol.ItemStack
  alias Valimc.World.Maps
  alias Valimc.World.Maps.MapData

  @pending "minecraft:map_post_processing"

  defp map(scale, count \\ 1) do
    id = Maps.create(MapData.fresh("minecraft:overworld", 0, 0, scale))
    %{ItemStack.new("filled_map", count) | components: %{"minecraft:map_id" => id}}
  end

  defp locked(map) do
    id = Maps.lock(MapItems.id(map))
    %{map | components: %{"minecraft:map_id" => id}}
  end

  defp inventory(map, addition, slots \\ %{}),
    do: %{Inventory.new() | payments: {map, addition}, slots: slots}

  defp click(inventory, action, slot, button \\ 0) do
    {:ok, nil, next, drops} =
      Click.plan(Menu.cartography(), nil, inventory, action, slot, button)

    {next, drops}
  end

  test "paper, an empty map and a glass pane by scale and lock" do
    paper = ItemStack.new("paper")
    pane = ItemStack.new("glass_pane")
    empty = ItemStack.new("map")

    for scale <- 0..4 do
      map = map(scale, 3)
      larger = Cartography.result(map, paper)
      if scale < 4, do: assert(larger.components[@pending] == "scale"), else: refute(larger)
      assert %{count: 1, components: %{@pending => "lock"}} = Cartography.result(map, pane)
      assert Cartography.result(map, empty) == %{map | count: 2}

      locked = locked(map)
      refute Cartography.result(locked, paper)
      refute Cartography.result(locked, pane)
      assert Cartography.result(locked, empty) == %{locked | count: 2}
    end

    refute Cartography.result(nil, paper)
    refute Cartography.result(map(0), nil)
    # A map nobody has drawn or made.
    unknown = %{map(0) | components: %{"minecraft:map_id" => 2_000_000_000}}
    refute Cartography.result(unknown, empty)
  end

  test "a result becomes a new map when it is taken, not before" do
    map = map(1)
    old = MapItems.id(map)
    {next, []} = click(inventory(map, ItemStack.new("paper", 2)), :pickup, 2)
    assert next.payments == {nil, ItemStack.new("paper")}
    assert %{components: %{"minecraft:map_id" => new}} = next.carried
    refute Map.has_key?(next.carried.components, @pending)
    assert new != old
    assert %{scale: 2, locked: false} = Maps.header(new)
    assert %{scale: 1} = Maps.header(old)

    {next, []} = click(inventory(map, ItemStack.new("glass_pane")), :swap, 2, 4)
    assert next.payments == {nil, nil}
    assert %{locked: true, scale: 1} = Maps.header(MapItems.id(next.slots[40]))
    assert %{locked: false} = Maps.header(old)

    {next, [dropped]} = click(inventory(map, ItemStack.new("map")), :throw, 2)
    assert dropped == %{map | count: 2}
    assert next.payments == {nil, nil}
  end

  test "shift-clicks" do
    map = map(0, 2)
    paper = ItemStack.new("paper", 5)
    stone = ItemStack.new("stone")
    slots = %{9 => map, 36 => paper, 37 => stone}

    # Window slots 3 to 29 are the inventory, 30 to 38 the hotbar.
    {next, []} = click(inventory(nil, nil, slots), :quick_move, 3)
    {next, []} = click(next, :quick_move, 30)
    assert next.payments == {map, paper}
    {next, []} = click(next, :quick_move, 31)
    assert next.slots == %{9 => stone}

    # Every map the inputs make, each its own.
    {made, []} = click(next, :quick_move, 2)
    assert made.payments == {nil, %{paper | count: 3}}
    assert %{44 => a, 43 => b} = made.slots
    assert MapItems.id(a) != MapItems.id(b)

    {back, []} = click(next, :quick_move, 0)
    assert elem(back.payments, 0) == nil
    assert Enum.any?(back.slots, fn {_, stack} -> stack == map end)

    # Not without room, and then no map is made.
    full = Map.new(9..44, &{&1, ItemStack.new("stone", 64)})
    {same, []} = click(inventory(map, paper, full), :quick_move, 2)
    assert same.payments == {map, paper}

    # Of two copies the one without room is gone.
    room = Map.put(full, 20, %{map | count: 63})
    {next, []} = click(inventory(%{map | count: 1}, ItemStack.new("map"), room), :quick_move, 2)
    assert next.payments == {nil, nil}
    assert next.slots[20].count == 64
  end

  test "only maps, and only what makes something of them, go in" do
    menu = Menu.cartography()
    assert Menu.may_place?(menu, {:payment, 0}, map(0))
    refute Menu.may_place?(menu, {:payment, 0}, ItemStack.new("map"))

    for name <- ~w(paper map glass_pane),
        do: assert(Cartography.may_place?(1, ItemStack.new(name)))

    refute Cartography.may_place?(1, map(0))
    # The result slot takes nothing.
    held = %{inventory(nil, nil) | carried: map(0)}
    assert {%{carried: carried, payments: {nil, nil}}, []} = click(held, :pickup, 2)
    assert carried == held.carried
  end
end
