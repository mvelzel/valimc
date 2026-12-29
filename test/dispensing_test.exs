defmodule Valimc.DispensingTest do
  use ExUnit.Case, async: true
  alias Valimc.Blocks.Dispensing
  alias Valimc.Protocol.ItemStack

  test "items dispense by the behaviours their component names, in order" do
    behaviours = &Dispensing.behaviours(ItemStack.new(&1))
    assert behaviours.("stick") == [:equip_sulfur_cube, :drop_item]
    refute Dispensing.swallowed?(ItemStack.new("stick"))
    assert Dispensing.swallowed?(ItemStack.new("dirt"))
    assert behaviours.("cod_bucket") == [:empty_bucket, :drop_item]
    assert behaviours.("water_bucket") == [:empty_bucket, :drop_item]
    assert behaviours.("bucket") == [:fill_bucket, :drop_item]
    assert behaviours.("iron_helmet") == [:equip, :drop_item]
    assert behaviours.("brush") == [:brush_armadillo]
    assert behaviours.("hopper_minecart") == [:place_minecart, :drop_item]
    assert behaviours.("honeycomb") == [{:transform_block, "minecraft:honeycomb"}, :drop_item]

    assert [shoot_projectile: %{sound: {"minecraft:entity.wind_charge.throw", 0.5, _}}] =
             behaviours.("wind_charge")

    assert [shoot_projectile: %{sound: {"minecraft:entity.blaze.shoot", 2.0, _}} = fire] =
             behaviours.("fire_charge")

    assert Dispensing.flies_as(ItemStack.new("fire_charge")) == "minecraft:small_fireball"

    # A fire charge starts a whole block out; an arrow 0.7 out and 0.1 up.
    assert Dispensing.launch({0, 64, 0}, {1, 0, 0}, fire) == {1.5, 64.5, 0.5}
    [shoot_projectile: arrow] = behaviours.("arrow")
    {x, y, _} = Dispensing.launch({0, 64, 0}, {1, 0, 0}, arrow)
    assert_in_delta x, 1.2, 1.0e-6
    assert_in_delta y, 64.6, 1.0e-6
    assert {arrow.power, arrow.uncertainty} == {1.100000023841858, 6.0}

    [shoot_projectile: bottle] = behaviours.("experience_bottle")
    assert {bottle.power, bottle.uncertainty} == {1.375, 3.0}
  end

  test "a boat goes into the water in front or over it, facing away; elsewhere the next is tried" do
    assert [:place_boat, _] = Dispensing.behaviours(ItemStack.new("oak_boat"))
    [water, stone] = Enum.map(["water", "stone"], &Valimc.Data.Blocks.default_state/1)
    into = Dispensing.boat({0, 64, 0}, {-1, 0, 0}, 1.375, water, stone)
    assert into == {:ok, {-0.75, 65.5, 0.5}, 90.0}
    over = Dispensing.boat({0, 64, 0}, {0, 0, 1}, 1.375, 0, water)
    assert over == {:ok, {0.5, 64.5, 1.75}, 0.0}
    assert Dispensing.boat({0, 64, 0}, {0, 0, 1}, 1.375, 0, stone) == :next
    assert Dispensing.boat({0, 64, 0}, {0, 0, 1}, 1.375, stone, water) == :next
  end

  test "a minecart goes onto the rail in front or the one below that; elsewhere the next is tried" do
    assert [:place_minecart, _] = Dispensing.behaviours(ItemStack.new("chest_minecart"))

    [flat, slope] =
      for shape <- ["north_south", "ascending_east"],
          do: Valimc.Data.Blocks.state("rail", %{"shape" => shape})

    stone = Valimc.Data.Blocks.default_state("stone")
    east = {1, 0, 0}
    assert Dispensing.cart({0, 64, 0}, east, flat, stone) == {:ok, {1.625, 64.1, 0.5}}
    assert Dispensing.cart({0, 64, 0}, east, slope, stone) == {:ok, {1.625, 64.6, 0.5}}
    assert Dispensing.cart({0, 64, 0}, east, 0, flat) == {:ok, {1.625, 63.1, 0.5}}
    assert Dispensing.cart({0, 64, 0}, east, 0, slope) == {:ok, {1.625, 63.6, 0.5}}
    assert Dispensing.cart({0, 64, 0}, {0, -1, 0}, 0, slope) == {:ok, {0.5, 62.1, 0.5}}
    assert Dispensing.cart({0, 64, 0}, east, stone, flat) == :next
    assert Dispensing.cart({0, 64, 0}, east, 0, stone) == :next
  end

  test "a random filled slot as getRandomSlot draws it, else none" do
    stone = ItemStack.new("stone")
    assert Dispensing.random_slot(Tuple.duplicate(nil, 9), fn _ -> 0 end) == nil
    slots = {nil, stone, nil, stone, stone, nil, nil, nil, nil}
    # Each later filled slot replaces the choice on a zero draw.
    assert Dispensing.random_slot(slots, fn _ -> 0 end) == 4
    assert Dispensing.random_slot(slots, fn odds -> if odds == 1, do: 0, else: 1 end) == 1
  end

  test "insertItem merges, then fills empty slots; the rest comes back" do
    full = ItemStack.new("bucket", 16)
    slots = {ItemStack.new("bucket", 15), full, nil}

    assert Dispensing.insert(slots, ItemStack.new("bucket", 3)) ==
             {{full, full, ItemStack.new("bucket", 2)}, nil}

    assert Dispensing.insert({full, full}, ItemStack.new("bucket")) ==
             {{full, full}, ItemStack.new("bucket")}
  end
end
