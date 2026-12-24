defmodule Valimc.FullChunkTest do
  @moduledoc """
  Structure templates' block entities in the region store's parts (VMC-025f5):
  each goes on as its compound (a village's smoker once stopped its chunks
  from generating).
  """
  use ExUnit.Case, async: true
  alias Valimc.Worldgen.FullChunk

  @smoker ~s({Items:[],RecipesUsed:{},cooking_time_spent:0s,cooking_total_time:0s,id:"minecraft:smoker",lit_time_remaining:0s,lit_total_time:0s})

  defp entity(block, kind, nbt, loot \\ nil) do
    %{
      position: {1, 64, 2},
      state: Valimc.Data.Blocks.default_state(block),
      kind: kind,
      nbt: nbt,
      loot_table: loot,
      loot_seed: if(loot, do: 7, else: 0),
      spawner_entity: nil,
      bees: [],
      exit: nil
    }
  end

  defp parts(entity) do
    chunk = %{
      x: 0,
      z: 0,
      image: <<>>,
      marks: [],
      fluid_ticks: [],
      block_ticks: [],
      block_entities: [entity]
    }

    FullChunk.parts([chunk], %{}, [])
  end

  test "a template's containers go to the section as their compounds" do
    for entity <- [
          entity("smoker", "minecraft:smoker", @smoker),
          entity(
            "chest",
            "minecraft:chest",
            ~s({id:"minecraft:chest"}),
            "minecraft:chests/village/village_butcher"
          )
        ] do
      assert {:ok, %{block_entities: %{{1, 64, 2} => {type, nbt}}}} = parts(entity)
      assert type == Valimc.Blocks.BlockEntityTypes.type_id(entity.state)
      assert {:ok, {:compound, _}} = Valimc.Data.NBT.read(nbt)
    end
  end

  # VMC-081k: a job hands its post-processing on frozen.
  test "a compacted full chunk carries its post-processing as one binary" do
    marks = for y <- 0..40, do: {3, y, 4}
    full = %{x: 0, z: 0, image: <<>>, marks: marks, fluid_ticks: [{{3, 1, 4}, "water"}]}
    full = Map.merge(full, %{block_ticks: [], block_entities: []})
    compact = FullChunk.compact(full)
    assert {:frozen, binary} = compact.post
    assert is_binary(binary)
    refute Map.has_key?(compact, :marks)
    assert FullChunk.expand(compact) == full
    assert FullChunk.compact(%{full | marks: [], fluid_ticks: []}).post == nil

    {:ok, raw} = FullChunk.parts([full], %{}, [])
    {:ok, frozen} = FullChunk.parts([compact], %{}, [])
    assert frozen.post_processing == %{{0, 0} => compact.post}
    assert raw.post_processing == %{{0, 0} => {marks, full.fluid_ticks}}
    assert Map.delete(frozen, :post_processing) == Map.delete(raw, :post_processing)
  end
end

defmodule Valimc.FullChunkEntitiesTest do
  @moduledoc """
  The entities generation added (VMC-042b) become body records of any type:
  a template's villager reads its NBT (VMC-044a1) and keeps its persistence,
  a mineshaft's chest minecart its loot, a frame faces its wall, a shulker's random yaw is drawn.
  """
  use ExUnit.Case, async: true
  alias Valimc.Entity.{Body, Store}
  alias Valimc.Protocol.ItemTypes
  alias Valimc.Worldgen.FullChunk

  defp entity(kind, nbt, persistent, yaw \\ 0.0),
    do: %{
      kind: kind,
      position: {1.5, 64.0, 2.5},
      yaw: yaw,
      nbt: nbt,
      persistent: persistent,
      rides: false
    }

  # A drowned's or a zombie villager's `finalizeSpawn` (VMC-046f1).
  test "a mob that generation seats rides the one before it" do
    on = &%{entity(&1, &2, true) | rides: true}
    bare = &entity(&1, nil, false)

    drowned =
      ~s({drop_chances:{offhand:2.0f},equipment:{mainhand:{id:"minecraft:trident",count:1},) <>
        ~s(offhand:{id:"minecraft:nautilus_shell",count:1}}})

    mobs = [
      bare.("minecraft:chicken"),
      on.("minecraft:zombie_villager", "{IsBaby:1b}"),
      bare.("minecraft:zombie_nautilus"),
      on.("minecraft:drowned", drowned),
      bare.("minecraft:chicken")
    ]

    assert [chicken, baby, nautilus, drowned, alone] =
             FullChunk.entity_records([%{entities: mobs}])

    assert chicken.data.jockey and not alone.data.jockey
    assert baby.mob.vehicle == chicken.uuid and baby.data.baby
    assert drowned.mob.vehicle == nautilus.uuid and not drowned.data.baby
    # What its spawn drew it wears, and drops as that says (VMC-097d).
    assert drowned.mob.equipment.mainhand.item_id == ItemTypes.id("minecraft:trident")
    assert drowned.mob.equipment.offhand.item_id == ItemTypes.id("minecraft:nautilus_shell")
    assert drowned.mob.drop_chances == %{offhand: 2.0}
    assert drowned.mob.persistent and not Map.has_key?(drowned, :preserved)
    for r <- [chicken, nautilus, alone], do: refute(Map.has_key?(r.mob, :vehicle))
  end

  test "generated entities of every type are kept with what generation gave them" do
    villager =
      ~s({PersistenceRequired:1b,VillagerData:{profession:"minecraft:cleric"},id:"minecraft:villager"})

    loot = ~s({LootTable:"minecraft:chests/abandoned_mineshaft",LootTableSeed:7L})

    records =
      FullChunk.entity_records([
        %{
          entities: [
            entity("minecraft:villager", villager, true),
            entity("minecraft:chest_minecart", loot, false),
            entity("minecraft:item_frame", "{Facing:4b}", false, 90.0),
            entity("minecraft:shulker", nil, false, nil)
          ]
        }
      ])

    assert [villager_record, cart, frame, shulker] = records

    {:ok, store} = Store.restore({0, 0}, records)
    assert map_size(store.entries) == 4

    {:ok, body} = Body.restore(villager_record)

    assert body.type == "minecraft:villager" and body.mob.persistent and body.preserved == nil
    assert %{profession: "minecraft:cleric", finalized: true} = body.data

    # A mineshaft's minecart holds its loot table (VMC-046b2).
    assert cart.kind == :object and not Map.has_key?(cart, :preserved)
    assert %{loot_table: "minecraft:chests/abandoned_mineshaft", loot_seed: 7} = cart.data
    {:ok, frame} = Body.restore(frame)
    # West: the 3D value of a frame turned 90°.
    assert Body.spawn_data(frame) == 4
    {yaw, _, _} = shulker.rotation
    assert yaw >= 0.0 and yaw < 360.0
  end
end
