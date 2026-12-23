defmodule Valimc.AnvilEntityTest do
  @moduledoc "Vanilla entity compounds as ValiMC holds them (VMC-021e2)."
  use ExUnit.Case, async: true
  alias Valimc.Storage.Anvil.Entity
  alias Valimc.Data.NBT
  alias Valimc.Protocol.{ItemData, ItemStack}

  @uuid <<1::32, 2::32, 3::32, 4::32>>

  defp doubles(values), do: {:list, {:double, Enum.map(values, &<<&1 * 1.0::float-64>>)}}

  defp item(extra \\ %{}) do
    {:compound,
     Map.merge(
       %{
         "id" => {:string, "minecraft:item"},
         "UUID" => {:int_array, @uuid},
         "Pos" => doubles([1.5, 70.0, -2.25]),
         "Motion" => doubles([0.1, -0.2, 0.0]),
         "Age" => {:short, 120},
         "PickupDelay" => {:short, 10},
         "OnGround" => {:byte, 1},
         "Item" => ItemData.tag(ItemStack.new("stone", 3))
       },
       extra
     )}
  end

  test "owned and riding items and every other entity are preserved" do
    for extra <- [
          %{"Owner" => {:int_array, @uuid}},
          %{"Passengers" => NBT.list([item()])},
          %{"Pos" => doubles([4.0e7, 70.0, 0.0])},
          %{"UUID" => {:int_array, <<1::32>>}},
          %{"id" => {:string, "minecraft:experience_orb"}}
        ],
        do: assert(Entity.convert(item(extra)) == :preserve)
  end

  test "an item record writes back to a compound that converts to the same record" do
    {:item, record} = Entity.convert(item())
    assert Entity.convert(Entity.item_tag(record)) == {:item, record}
  end

  test "the item's live water observation is not persisted in vanilla NBT" do
    {:item, record} = Entity.convert(item())
    wet = put_in(record.motion.in_water, true)
    assert Entity.convert(Entity.item_tag(wet)) == {:item, record}
  end

  test "an XP orb becomes an imported birth with its body; its compound converts back" do
    orb = fn extra ->
      {:compound,
       Map.merge(
         %{
           "id" => {:string, "minecraft:experience_orb"},
           "UUID" => {:int_array, @uuid},
           "Pos" => doubles([4.5, 64.0, 4.5]),
           "Motion" => doubles([0.0, -0.08, 0.0]),
           "Age" => {:short, 150},
           "Value" => {:short, 7},
           "Count" => {:int, 3},
           "OnGround" => {:byte, 1}
         },
         extra
       )}
    end

    assert {:orb, converted} = Entity.convert(orb.(%{}))

    assert %{uuid: @uuid, position: {4.5, 64.0, 4.5}, age: 150, value: 7, count: 3} = converted
    assert converted.on_ground and not converted.no_gravity
    assert {:orb, %{age: 5999}} = Entity.convert(orb.(%{"Age" => {:short, 7000}}))
    assert {:orb, %{count: 1}} = Entity.convert(orb.(%{"Count" => nil}) |> drop_nil())

    for bad <- [
          %{"Value" => {:short, 0}},
          %{"Count" => {:int, 0}},
          %{"Passengers" => NBT.list([])}
        ],
        do: assert(Entity.convert(orb.(bad)) == :preserve)

    tag = Entity.orb_tag(@uuid, 7, 3, converted)
    assert Entity.convert(tag) == {:orb, converted}
  end

  test "a boat becomes its body with its chest or loot table, and writes back" do
    boat = fn type, extra ->
      {:compound, fields} = item(extra)

      {:compound,
       fields
       |> Map.drop(~w(Item Age PickupDelay))
       |> Map.merge(%{
         "id" => {:string, type},
         "Rotation" => {:list, {:float, [<<90.0::float-32>>, <<0.0::float-32>>]}},
         "CustomName" => {:string, "Ferry"},
         "Invulnerable" => {:byte, 0}
       })
       |> Map.merge(extra)}
    end

    {:compound, stack} = ItemData.tag(ItemStack.new("stone", 3))
    items = NBT.list([{:compound, Map.put(stack, "Slot", {:byte, 26})}])
    raft = boat.("minecraft:bamboo_chest_raft", %{"Items" => items})
    assert {:body, record} = Entity.convert(raft)
    assert record.data.items == %{26 => ItemStack.new("stone", 3)}
    assert {90.0, _, _} = record.rotation
    assert record.custom_name == {:string, "Ferry"}
    {x, z} = {1.5, -2.25}
    key = Valimc.Data.Grid.region_key(Valimc.Data.Grid.chunk_key(x, z))
    assert Valimc.Entity.Store.valid_record?(key, record)
    assert Entity.convert(Entity.boat_tag(record)) == {:body, record}

    table = %{"LootTable" => {:string, "minecraft:chests/simple_dungeon"}}
    unopened = boat.("minecraft:oak_chest_boat", Map.put(table, "LootTableSeed", {:long, -5}))
    assert {:body, record} = Entity.convert(unopened)
    assert %{loot_table: "minecraft:chests/simple_dungeon", loot_seed: -5} = record.data
    assert Entity.convert(Entity.boat_tag(record)) == {:body, record}

    # Something ValiMC would lose keeps the whole compound.
    for extra <- [
          %{"Passengers" => NBT.list([item()])},
          %{"Invulnerable" => {:byte, 1}},
          %{"Items" => items},
          %{"leash" => {:int_array, @uuid}}
        ],
        do: assert(Entity.convert(boat.("minecraft:oak_boat", extra)) == :preserve)
  end

  defp drop_nil({:compound, fields}),
    do: {:compound, Map.reject(fields, fn {_, v} -> v == nil end)}
end
