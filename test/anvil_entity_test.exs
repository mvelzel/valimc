defmodule Valimc.AnvilEntityTest do
  @moduledoc "Vanilla entity compounds as ValiMC holds them (VMC-021e2)."
  use ExUnit.Case, async: true
  alias Valimc.Storage.Anvil.Entity
  alias Valimc.Data.NBT
  alias Valimc.Entity.Tags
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
    {:live, [record]} = Entity.convert(item())
    assert Entity.convert(compound(record)) == {:live, [record]}
  end

  test "the item's live water observation is not persisted in vanilla NBT" do
    {:live, [record]} = Entity.convert(item())
    wet = put_in(record.motion.in_water, true)
    assert Entity.convert(compound(wet)) == {:live, [record]}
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

    assert {:live, [converted]} = Entity.convert(orb.(%{}))

    assert %{uuid: @uuid, x: 4.5, y: 64.0, z: 4.5, age: 150, value: 7, count: 3} = converted
    assert converted.saved.on_ground and not converted.saved.no_gravity
    assert {:live, [%{age: 5999}]} = Entity.convert(orb.(%{"Age" => {:short, 7000}}))
    assert {:live, [%{count: 1}]} = Entity.convert(orb.(%{"Count" => nil}) |> drop_nil())

    for bad <- [
          %{"Value" => {:short, -1}},
          %{"Count" => {:int, 0}},
          %{"Passengers" => NBT.list([item()])}
        ],
        do: assert(Entity.convert(orb.(bad)) == :preserve)

    tag = compound(converted)
    assert Entity.convert(tag) == {:live, [converted]}
  end

  test "a tame wolf keeps its owner, order, armour, lead and anger both ways" do
    owner = <<7::128>>
    armor = ItemData.tag(ItemStack.new("wolf_armor"))

    wolf = fn extra ->
      {:compound, fields} = item()

      {:compound,
       fields
       |> Map.drop(~w(Item Age PickupDelay))
       |> Map.merge(%{
         "id" => {:string, "minecraft:wolf"},
         "Health" => NBT.float(31.0),
         "HurtTime" => {:short, 4},
         "DeathTime" => {:short, 0},
         "FallFlying" => {:byte, 0},
         "Brain" => {:compound, %{"memories" => {:compound, %{}}}},
         "Owner" => {:int_array, owner},
         "Sitting" => {:byte, 1},
         "CollarColor" => {:byte, 3},
         "variant" => {:string, "minecraft:ashen"},
         "sound_variant" => {:string, "minecraft:puglin"},
         "anger_end_time" => {:long, 5_000_000_000},
         "angry_at" => {:int_array, <<9::128>>},
         "equipment" => {:compound, %{"body" => armor}},
         "leash" => {:compound, %{"UUID" => {:int_array, owner}}},
         "attributes" =>
           NBT.list([
             {:compound, %{"id" => {:string, "minecraft:max_health"}, "base" => NBT.double(40.0)}}
           ])
       })
       |> Map.merge(extra)}
    end

    assert {:live, [record]} = Entity.convert(wolf.(%{}))

    assert %{owner: ^owner, tame: true, ordered: true, sitting: true, collar: 3} = record.data
    assert %{variant: "minecraft:ashen", anger_end: 5_000_000_000} = record.data
    assert record.mob.leash.holder == {:player, owner}
    assert {:compound, saved} = tag = compound(record)
    assert saved["Health"] == NBT.float(31.0)
    assert saved["equipment"] == {:compound, %{"body" => armor}}
    assert Entity.convert(tag) == {:live, [record]}

    # Without an owner it is wild, with a wild wolf's health.
    {:compound, wild} = wolf.(%{})
    assert {:live, [record]} = Entity.convert({:compound, Map.delete(wild, "Owner")})
    refute record.data.tame
    assert {:compound, %{"Health" => health}} = compound(record)
    assert health == NBT.float(8.0)

    for extra <- [
          %{"Passengers" => NBT.list([item()])},
          %{"variant" => {:string, "other:wolf"}},
          %{"Health" => NBT.float(0.0)}
        ],
        do: assert(Entity.convert(wolf.(extra)) == :preserve)

    # What it says beyond the modelled fields stays with it.
    said = %{"Silent" => {:byte, 1}, "Tags" => NBT.list([{:string, "pet"}])}
    assert {:live, [record]} = Entity.convert(wolf.(said))
    assert Tags.fields(record.preserved) == said
    assert Entity.convert(compound(record)) == {:live, [record]}
  end

  test "a horse keeps its coat, temper, owner and attributes, a llama its strength" do
    save = fn type, health, extra ->
      {:compound, fields} = item()

      {:compound,
       fields
       |> Map.drop(~w(Item Age PickupDelay))
       |> Map.merge(%{
         "id" => {:string, "minecraft:" <> type},
         "Health" => NBT.float(health),
         "HurtTime" => {:short, 0},
         "DeathTime" => {:short, 0},
         "Brain" => {:compound, %{"memories" => {:compound, %{}}}},
         "EatingHaystack" => {:byte, 0},
         "Bred" => {:byte, 1},
         "Temper" => {:int, 40},
         "Tame" => {:byte, 1}
       })
       |> Map.merge(extra)}
    end

    base = fn id, value ->
      {:compound, %{"id" => {:string, "minecraft:" <> id}, "base" => NBT.double(value)}}
    end

    owner = <<7::128>>
    saddle = ItemData.tag(ItemStack.new("saddle"))

    horse =
      save.("horse", 27.0, %{
        "Owner" => {:int_array, owner},
        # White markings on a chestnut.
        "Variant" => {:int, 0x0102},
        "equipment" => {:compound, %{"saddle" => saddle}},
        "attributes" =>
          NBT.list([
            base.("max_health", 28.0),
            base.("movement_speed", 0.25),
            base.("jump_strength", 0.75)
          ])
      })

    assert {:live, [record]} = Entity.convert(horse)
    assert %{owner: ^owner, tame: true, bred: true, temper: 40, variant: 0x0102} = record.data
    assert record.mob.attributes["minecraft:jump_strength"].base == 0.75
    assert {:compound, saved} = tag = compound(record)
    assert saved["Health"] == NBT.float(27.0)
    assert saved["equipment"] == {:compound, %{"saddle" => saddle}}
    assert Entity.convert(tag) == {:live, [record]}

    # A tame one nobody owns, and a wild one that remembers an owner.
    assert {:live, [%{data: %{tame: true, owner: nil}}]} = Entity.convert(save.("mule", 9.0, %{}))
    wild = save.("donkey", 9.0, %{"Tame" => {:byte, 0}, "Owner" => {:int_array, owner}})
    assert {:live, [%{data: %{tame: false, owner: ^owner}}]} = Entity.convert(wild)

    # What lies in a chest stays with it.
    apple =
      {:compound,
       %{"id" => {:string, "minecraft:apple"}, "count" => {:int, 3}, "Slot" => {:byte, 1}}}

    llama =
      save.("llama", 20.0, %{
        "ChestedHorse" => {:byte, 1},
        "Items" => NBT.list([apple]),
        "Strength" => {:int, 4},
        "Variant" => {:int, 2}
      })

    assert {:live, [record]} = Entity.convert(llama)
    assert %{chest: true, strength: 4, variant: 2} = record.data
    assert record.data.items == %{1 => ItemStack.new("apple", 3)}
    assert {:compound, saved} = tag = compound(record)
    assert saved["Items"] == NBT.list([apple])
    assert Entity.convert(tag) == {:live, [record]}

    # A camel sits as it sat, and is saved tame whatever its flag says.
    camel = save.("camel", 20.0, %{"Tame" => {:byte, 0}, "LastPoseTick" => {:long, -4000}})
    assert {:live, [record]} = Entity.convert(camel)
    assert %{tame: false, pose_tick: -4000} = record.data

    assert {:compound, %{"Tame" => {:byte, 1}, "LastPoseTick" => {:long, -4000}}} =
             compound(record)

    # A nautilus keeps who tamed it, its dead kin its variant (VMC-046d3).
    fish = %{"Owner" => {:int_array, owner}, "variant" => {:string, "minecraft:warm"}}
    assert {:live, [record]} = Entity.convert(save.("zombie_nautilus", 15.0, fish))
    assert %{tame: true, owner: ^owner, variant: "minecraft:warm"} = record.data
    assert {:compound, saved} = tag = compound(record)
    assert Map.take(saved, Map.keys(fish)) == fish
    assert Entity.convert(tag) == {:live, [record]}

    trap = %{"SkeletonTrap" => {:byte, 1}, "SkeletonTrapTime" => {:int, 60}}
    assert {:live, [record]} = Entity.convert(save.("skeleton_horse", 15.0, trap))
    assert %{trap: true, trap_time: 60} = record.data
    assert {:compound, saved} = compound(record)
    assert Map.take(saved, Map.keys(trap)) == trap
  end

  test "items and orbs keep their tags and names" do
    said = %{"Tags" => NBT.list([{:string, "loot"}]), "CustomName" => {:string, "Prize"}}
    assert {:live, [record]} = Entity.convert(item(said))
    assert Tags.fields(record.preserved) == said
    assert {:compound, written} = compound(record)
    assert Map.take(written, Map.keys(said)) == said

    fields = %{"id" => {:string, "minecraft:experience_orb"}, "Value" => {:short, 3}}
    assert {:live, [orb]} = Entity.convert(item(Map.merge(said, fields)))
    # An orb has no stack.
    assert Tags.read(orb.preserved) == ["loot"]
    assert {:compound, written} = compound(orb)
    assert Map.take(written, Map.keys(said)) == said
  end

  test "tame cats, ocelots and parrots keep what is theirs both ways (VMC-043h)" do
    owner = <<7::128>>

    pet = fn type, health, extra ->
      {:compound, fields} = item()

      {:compound,
       fields
       |> Map.drop(~w(Item Age PickupDelay))
       |> Map.merge(%{"id" => {:string, type}, "Health" => NBT.float(health)})
       |> Map.merge(extra)}
    end

    cat = %{
      "Owner" => {:int_array, owner},
      "Sitting" => {:byte, 1},
      "CollarColor" => {:byte, 11},
      "variant" => {:string, "minecraft:jellie"},
      "sound_variant" => {:string, "minecraft:royal"}
    }

    assert {:live, [record]} = Entity.convert(pet.("minecraft:cat", 7.0, cat))
    assert %{owner: ^owner, tame: true, ordered: true, sitting: true, collar: 11} = record.data
    assert %{variant: "minecraft:jellie", sound_variant: "minecraft:royal"} = record.data
    assert {:compound, saved} = tag = compound(record)
    for {key, value} <- cat, do: assert(saved[key] == value)
    assert Entity.convert(tag) == {:live, [record]}

    trusting = pet.("minecraft:ocelot", 10.0, %{"Trusting" => {:byte, 1}})
    assert {:live, [%{data: %{trusting: true}} = record]} = Entity.convert(trusting)
    assert Entity.convert(compound(record)) == {:live, [record]}

    parrot = &pet.("minecraft:parrot", 6.0, %{"Owner" => {:int_array, owner}, "Variant" => &1})
    assert {:live, [record]} = Entity.convert(parrot.({:int, 4}))
    assert %{variant: 4, tame: true, owner: ^owner} = record.data
    assert Entity.convert(compound(record)) == {:live, [record]}
    # Vanilla reads any other number as the nearest it has.
    assert {:live, [%{data: %{variant: 4}}]} = Entity.convert(parrot.({:int, 9}))
  end

  test "foxes, pandas and polar bears keep what is theirs both ways (VMC-043i)" do
    beast = fn type, health, extra ->
      {:compound, fields} = item()

      {:compound,
       fields
       |> Map.drop(~w(Item Age PickupDelay))
       |> Map.merge(%{"id" => {:string, type}, "Health" => NBT.float(health)})
       |> Map.merge(extra)}
    end

    fox = %{
      "Type" => {:string, "snow"},
      "Trusted" => {:list, {:int_array, [<<7::128>>, <<8::128>>]}},
      "Sleeping" => {:byte, 1},
      "Sitting" => {:byte, 0},
      "Crouching" => {:byte, 0},
      "CanPickUpLoot" => {:byte, 1}
    }

    assert {:live, [record]} = Entity.convert(beast.("minecraft:fox", 7.0, fox))
    assert %{variant: "snow", trusted: [<<7::128>>, <<8::128>>], asleep: true} = record.data
    assert {:compound, saved} = tag = compound(record)
    for {key, value} <- fox, do: assert(saved[key] == value)
    assert Entity.convert(tag) == {:live, [record]}

    genes = %{
      "MainGene" => {:string, "weak"},
      "HiddenGene" => {:string, "playful"},
      "CanPickUpLoot" => {:byte, 1}
    }

    assert {:live, [record]} = Entity.convert(beast.("minecraft:panda", 9.0, genes))
    assert %{main_gene: "weak", hidden_gene: "playful"} = record.data
    assert {:compound, saved} = tag = compound(record)
    for {key, value} <- genes, do: assert(saved[key] == value)
    assert Entity.convert(tag) == {:live, [record]}

    anger = %{"anger_end_time" => {:long, 900}, "angry_at" => {:int_array, <<7::128>>}}
    assert {:live, [record]} = Entity.convert(beast.("minecraft:polar_bear", 30.0, anger))
    assert %{anger_end: 900, angry_at: <<7::128>>} = record.data
    assert Entity.convert(compound(record)) == {:live, [record]}
  end

  test "a sulfur cube keeps its block, size, age and fuse both ways (VMC-043m6)" do
    {:compound, fields} = item()

    own = %{
      "Size" => {:int, 1},
      "wasOnGround" => {:byte, 1},
      "Age" => {:int, 100},
      "AgeLocked" => {:byte, 0},
      "pickup_timer" => {:int, 40},
      "from_bucket" => {:byte, 1},
      "fuse" => {:int, 60},
      "Invulnerable" => {:byte, 1},
      "equipment" => {:compound, %{"body" => ItemData.tag(ItemStack.new("tnt", 1))}}
    }

    tag =
      {:compound,
       fields
       |> Map.drop(~w(Item PickupDelay))
       |> Map.merge(%{"id" => {:string, "minecraft:sulfur_cube"}, "Health" => NBT.float(8.0)})
       |> Map.merge(own)}

    assert {:live, [record]} = Entity.convert(tag)
    # `Size` is saved one lower than it is.
    assert %{size: 2, age: 100, fuse: 60, pickup_timer: 40, invulnerable: true} = record.data
    assert record.mob.equipment[:body].item_id == ItemStack.new("tnt", 1).item_id
    assert {:compound, saved} = tag = compound(record)
    for {key, value} <- own, do: assert({key, saved[key]} == {key, value})
    assert Entity.convert(tag) == {:live, [record]}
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
    assert {:live, [record]} = Entity.convert(raft)
    assert record.data.items == %{26 => ItemStack.new("stone", 3)}
    assert {90.0, _, _} = record.rotation
    assert record.custom_name == {:string, "Ferry"}
    {x, z} = {1.5, -2.25}
    key = Valimc.Data.Grid.region_key(Valimc.Data.Grid.chunk_key(x, z))
    assert Valimc.Entity.Store.valid_record?(key, record)
    assert Entity.convert(compound(record)) == {:live, [record]}

    table = %{"LootTable" => {:string, "minecraft:chests/simple_dungeon"}}
    unopened = boat.("minecraft:oak_chest_boat", Map.put(table, "LootTableSeed", {:long, -5}))
    assert {:live, [record]} = Entity.convert(unopened)
    assert %{loot_table: "minecraft:chests/simple_dungeon", loot_seed: -5} = record.data
    assert Entity.convert(compound(record)) == {:live, [record]}

    # Something ValiMC would lose keeps the whole compound.
    for extra <- [
          %{"Passengers" => NBT.list([item()])},
          %{"Pos" => doubles([4.0e7, 70.0, 0.0])}
        ],
        do: assert(Entity.convert(boat.("minecraft:oak_boat", extra)) == :preserve)

    # Its lead, held by an entity or a fence's knot (VMC-097b).
    knot = {:int_array, <<4::signed-32, 70::signed-32, -9::signed-32>>}

    for {tag, holder} <- [
          {{:compound, %{"UUID" => {:int_array, @uuid}}}, {:player, @uuid}},
          {knot, {:knot, {4, 70, -9}}}
        ] do
      led = boat.("minecraft:oak_boat", %{"leash" => tag})
      assert {:live, [record]} = Entity.convert(led)
      assert %{holder: ^holder, restored: true} = record.data.leash
      assert Entity.convert(compound(record)) == {:live, [record]}
      assert {:compound, %{"leash" => ^tag}} = compound(record)
    end

    # Other data stays with the boat.
    kept = boat.("minecraft:oak_boat", %{"Invulnerable" => {:byte, 1}})
    assert {:live, [record]} = Entity.convert(kept)
    assert Tags.fields(record.preserved) == %{"Invulnerable" => {:byte, 1}}
    assert Entity.convert(compound(record)) == {:live, [record]}
  end

  test "a minecart becomes its body with what is its own, and writes back" do
    double = &{:double, <<&1::float-64>>}

    cart = fn type, extra ->
      {:compound, fields} = item(extra)
      own = %{"FlippedRotation" => {:byte, 1}, "HasTicked" => {:byte, 0}}

      {:compound,
       fields
       |> Map.drop(~w(Item Age PickupDelay))
       |> Map.merge(%{"id" => {:string, type}, "fall_distance" => double.(1.5)})
       |> Map.merge(own)
       |> Map.merge(extra)}
    end

    slab = %{"type" => {:string, "top"}, "waterlogged" => {:string, "false"}}
    shown = %{"id" => {:string, "minecraft:oak_slab"}, "properties" => {:compound, slab}}

    furnace =
      cart.("minecraft:furnace_minecart", %{
        "DisplayState" => {:compound, shown},
        "DisplayOffset" => {:int, -3},
        "Fuel" => {:short, 700},
        "PushX" => double.(0.25),
        "PushZ" => double.(-1.0)
      })

    assert {:live, [record]} = Entity.convert(furnace)
    slab = Valimc.Data.Blocks.state("oak_slab", %{"type" => "top", "waterlogged" => "false"})
    assert %{display: ^slab, offset: -3, fuel: 700, push_x: 0.25, push_z: -1.0} = record.data
    assert %{flipped: true, first: false, fall: 1.5} = record.data
    {:compound, written} = compound(record)
    {:compound, given} = furnace

    for name <- ~w(DisplayState DisplayOffset Fuel PushX PushZ FlippedRotation HasTicked
                   fall_distance),
        do: assert(written[name] == given[name])

    assert Entity.convert({:compound, written}) == {:live, [record]}

    table = %{"LootTable" => {:string, "minecraft:chests/abandoned_mineshaft"}}
    chest = cart.("minecraft:chest_minecart", Map.put(table, "LootTableSeed", {:long, 9}))
    assert {:live, [record]} = Entity.convert(chest)
    assert %{loot_table: "minecraft:chests/abandoned_mineshaft", loot_seed: 9} = record.data
    assert record.data.display == nil and record.data.offset == nil
    assert Entity.convert(compound(record)) == {:live, [record]}

    # VMC-046b3
    entity = fn id -> {:compound, %{"entity" => {:compound, %{"id" => {:string, id}}}}} end
    potential = {:compound, %{"data" => entity.("minecraft:cow"), "weight" => {:int, 2}}}
    float = &{:float, <<&1::float-32>>}

    for {name, own, data} <- [
          {"hopper", %{"Enabled" => {:byte, 0}}, %{enabled: false}},
          {"tnt",
           %{
             "fuse" => {:int, 12},
             "explosion_power" => float.(6.5),
             "explosion_speed_factor" => float.(0.5)
           }, %{fuse: 12, power: 6.5, speed_factor: 0.5}},
          {"spawner",
           %{
             "Delay" => {:short, 33},
             "MaxNearbyEntities" => {:short, 9},
             "SpawnData" => entity.("minecraft:pig"),
             "SpawnPotentials" => NBT.list([potential])
           }, %{delay: 33, max_nearby: 9, spawn_data: entity.("minecraft:pig")}},
          {"command_block",
           %{
             "Command" => {:string, "say hi"},
             "TrackOutput" => {:byte, 1},
             "LastOutput" => {:string, "done"},
             "UpdateLastExecution" => {:byte, 1},
             "LastExecution" => {:long, 77}
           }, %{command: "say hi", track: true, ran: 77, successes: 0}}
        ] do
      given = cart.("minecraft:#{name}_minecart", own)
      assert {:live, [record]} = Entity.convert(given), name
      assert Map.take(record.data, Map.keys(data)) == data
      {:compound, written} = compound(record)
      assert Map.take(written, Map.keys(own)) == own
      assert Entity.convert({:compound, written}) == {:live, [record]}
    end

    for extra <- [
          %{"DisplayState" => {:compound, %{"id" => {:string, "other:block"}}}},
          %{"Passengers" => NBT.list([item()])}
        ],
        do: assert(Entity.convert(cart.("minecraft:minecart", extra)) == :preserve)

    # A boat it carries (VMC-046g), which nothing else does.
    {:compound, boat} = cart.("minecraft:oak_boat", %{"UUID" => {:int_array, <<8::128>>}})
    riding = %{"Passengers" => NBT.list([{:compound, boat}])}
    assert {:live, [record, held] = both} = Entity.convert(cart.("minecraft:minecart", riding))
    assert held.mount == record.uuid and {held.x, held.z} == {record.x, record.z}
    assert [{_, written}] = Entity.tags(both)
    assert Entity.convert(written) == {:live, both}
    assert Entity.convert({:compound, Map.merge(boat, riding)}) == :preserve
  end

  defp drop_nil({:compound, fields}),
    do: {:compound, Map.reject(fields, fn {_, v} -> v == nil end)}

  # What an export writes of `record`.
  defp compound(record) do
    [{_chunk, tag}] = Valimc.Storage.Anvil.Entity.tags([record])
    tag
  end
end
