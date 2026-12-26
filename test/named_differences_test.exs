defmodule Valimc.NamedDifferencesTest do
  @moduledoc """
  What a pack's recipes and a command's components say where no command shows
  it (VMC-060a). `scripts/command_scripts/last_differences.txt` compares the
  rest with vanilla's server.
  """
  use ExUnit.Case, async: false
  alias Valimc.Blocks.{CookingRecipes, Lock, Loot}
  alias Valimc.Data.Tags
  alias Valimc.Entity.MobFacts
  alias Valimc.Menus.Recipes
  alias Valimc.Player.Advancements.{Packs, Predicate}
  alias Valimc.Protocol.{ItemStack, Packets, Wire}
  alias Valimc.Text.{Reader, Snbt}

  defp tag(text), do: text |> Reader.new() |> Snbt.parse() |> elem(0)

  defp stack(text) do
    {:ok, stack} = Valimc.Protocol.ItemData.stack(tag(text))
    stack
  end

  test "a lock asks for what a container, a potion, a firework or a trim is" do
    opens? = fn predicates, item ->
      lock = Lock.read({:compound, %{"predicates" => tag(predicates)}})
      Lock.opens?(lock, :survival, stack(item))
    end

    box = ~s({container:{items:{contains:[{items:"stone",count:{min:2}}]}}})
    full = ~s({id:"shulker_box",components:{container:[{slot:3,item:{id:"stone",count:2}}]}})
    assert opens?.(box, full)
    refute opens?.(box, String.replace(full, "count:2", "count:1"))
    refute opens?.(box, ~s({id:"stone"}))

    drink = ~s({potion_contents:{effects:{contains:[{speed:{amplifier:1}}]}}})
    assert opens?.(drink, ~s({id:"potion",components:{potion_contents:"strong_swiftness"}}))
    refute opens?.(drink, ~s({id:"potion",components:{potion_contents:"swiftness"}}))

    assert opens?.(
             ~s({fireworks:{flight_duration:2}}),
             ~s({id:"firework_rocket",components:{fireworks:{flight_duration:2}}})
           )

    trim = ~s({id:"iron_helmet",components:{trim:{material:"gold",pattern:"ward"}}})
    assert opens?.(~s({trim:{material:"gold"}}), trim)
    refute opens?.(~s({trim:{pattern:"eye"}}), trim)
    # One that does not read is no part of the lock.
    assert Lock.read({:compound, %{"predicates" => tag("{trim:{pattern:3}}")}}) in [
             nil,
             {:compound, %{}}
           ]
  end

  test "a lamb is dyed, and loot smelts, by the recipes of a pack" do
    files = %{
      "t:mix" =>
        ~s({"type":"crafting_shapeless","ingredients":["red_dye","white_dye"],"result":{"id":"lime_dye"}}),
      "t:plume" =>
        ~s({"type":"smelting","ingredient":"feather","cookingtime":5,"result":{"id":"paper","count":2,"components":{"custom_name":"Plume"}}})
    }

    {table, []} = Recipes.build(files, Tags.vanilla()["minecraft:item"])
    [white, lime, red] = [0, 5, 14]
    assert [red, white, lime] in MobFacts.sheep_mixes(table)
    refute [red, white, lime] in MobFacts.sheep_mixes(Recipes.vanilla())

    on_exit(fn -> Recipes.use_table(Recipes.vanilla()) end)
    Recipes.use_table(table)

    smelt = %{"type" => "minecraft:furnace_smelt"}
    feather = %{"type" => "minecraft:item", "name" => "minecraft:feather", "modifier" => [smelt]}
    pools = [%{"rolls" => 1, "entries" => [feather]}]
    tables = %{"t:plume" => %{"type" => "minecraft:block", "pools" => pools}}
    registries = Loot.registries(Tags.current(), CookingRecipes.smelting(table))
    {:ok, registry} = Valimc.Native.loot_registry(tables, registries)

    assert {:ok, [%{count: 2} = paper]} =
             Loot.block_drops(
               "t:plume",
               1,
               {0, 64, 0},
               %{state: Valimc.Data.Blocks.default_state("stone")},
               registry: registry
             )

    assert paper.components == stack(~s({id:"paper",components:{custom_name:"Plume"}})).components
  end

  test "a teleport by `~` tells the client what it moves by" do
    from = %{x: 10.0, y: 64.0, z: 10.0, yaw: 170.0, pitch: 0.0}
    to = %{from | x: 11.0, y: 70.0, yaw: -170.0}
    relative = %{axes: {true, false, true}, turns: {true, false}}
    {_, packet} = Packets.teleport_by(to, from, 3, relative)

    assert {3,
            <<1.0::float-64, 70.0::float-64, +0.0::float-64, 0::192, 20.0::float-32,
              +0.0::float-32, flags::32>>} =
             Wire.take_varint(IO.iodata_to_binary(packet))

    # X, Z and the yaw, and the motion on X and Z.
    assert flags == 0b10101101
  end

  test "an advancement asks what rod caught, and what it holds" do
    conditions = %{
      "rod" => %{"items" => "minecraft:fishing_rod"},
      "entity" => %{
        "type" => "minecraft:entity_properties",
        "entity" => "this",
        "predicate" => %{"minecraft:entity_type" => "minecraft:cow"}
      }
    }

    file = %{
      "criteria" => %{"a" => %{"trigger" => "fishing_rod_hooked", "conditions" => conditions}}
    }

    assert {%{"t:a" => _}, []} = Packs.read(%{"t:a" => JSON.encode!(file)})
    [entity: entity, rod: rod] = Predicate.compile("fishing_rod_hooked", conditions)
    assert Predicate.match?(rod, ItemStack.new("fishing_rod"), %{})
    refute Predicate.match?(entity, %{type: "minecraft:pig", position: {0, 0, 0}}, %{})
    assert Predicate.match?(entity, %{type: "minecraft:cow", position: {0, 0, 0}}, %{})
  end
end
