defmodule Valimc.EntityDataTest do
  @moduledoc """
  An entity's saved compound and what loading one changes (VMC-053q1), and
  what `/summon` makes of one (VMC-053q2). The `command_scripts` stage
  compares both with vanilla; here is what no command shows.
  """
  use ExUnit.Case, async: true
  alias Valimc.Data.{Blocks, BlockStateTag, NBT}
  alias Valimc.Entity.{Body, EntityData, EntityTag, MobFacts, Store, Tags}
  alias Valimc.Native
  alias Valimc.Text.{NbtPath, Reader, Snbt}

  @uuid <<1::128>>
  @at {0.5, 64.0, 0.5}

  setup_all do
    MobFacts.install!()
    :ok
  end

  defp fields(snbt) do
    {{:compound, fields}, _} = Snbt.parse_compound(Reader.new(snbt))
    fields
  end

  describe "scoreboard tags" do
    test "are added once, at most 1,024, and removed" do
      assert Tags.add([], "a") == ["a"]
      assert Tags.add(["a"], "a") == nil
      assert Tags.remove(["a", "b"], "a") == ["b"]
      assert Tags.remove(["a"], "b") == nil
      full = Enum.map(1..1024, &"t#{&1}")
      assert Tags.add(full, "one more") == nil
    end

    test "live in the text kept of an entity, beside other data" do
      text = Tags.text(Tags.put(fields("{Silent:1b}"), ["a", "b c"]))
      assert Tags.read(text) == ["a", "b c"]
      assert Tags.fields(text)["Silent"] == {:byte, 1}
      assert Tags.text(Tags.put(fields(~s({Tags:["a"]})), [])) == nil
      assert Tags.read(nil) == []
    end
  end

  describe "made/4" do
    test "makes an entity with its riders, each naming what it rides" do
      data =
        fields("""
        {Tags:["boat"],Passengers:[{id:"cow",Passengers:[{id:"minecraft:zombie",IsBaby:1b,Team:"red"}]},\
        {id:"minecraft:nothing"},{CustomName:"no type"}]}\
        """)

      assert {:ok, [{boat, nil}, {cow, nil}, {zombie, {:string, "red"}}]} =
               EntityData.made("minecraft:oak_boat", data, @at, @uuid)

      assert boat.uuid == @uuid and Tags.read(boat.preserved) == ["boat"]
      assert cow.mob.vehicle == @uuid
      assert zombie.mob.vehicle == cow.uuid
      assert zombie.data.baby
    end

    test "takes the uuid the data gives, and makes no item without a stack" do
      data = fields(~s({UUID:[I;1,2,3,4],Item:{id:"minecraft:stone",count:2}}))
      assert {:ok, [{item, nil}]} = EntityData.made("minecraft:item", data, @at, @uuid)
      assert item.uuid == <<1::32, 2::32, 3::32, 4::32>> and item.stack.count == 2
      assert {:ok, []} = EntityData.made("minecraft:item", %{}, @at, @uuid)
    end

    test "refuses a type ValiMC has no model of, also as a rider" do
      assert {:error, {:unmodelled_type, "minecraft:mannequin"}} =
               EntityData.made("minecraft:mannequin", %{}, @at, @uuid)

      data = fields(~s({Passengers:[{id:"minecraft:mannequin"}]}))

      assert {:error, {:unmodelled_type, "minecraft:mannequin"}} =
               EntityData.made("minecraft:cow", data, @at, @uuid)
    end
  end

  test "extra/2 is what a compound says beyond the fields and vanilla's fresh values" do
    assert EntityData.extra("minecraft:item", fields("{Rotation:[0f,0f],Age:5s}")) == nil
    kept = EntityData.extra("minecraft:item", fields(~s({Tags:["x"],Glowing:1b,Health:3s})))
    assert Tags.fields(kept) == fields(~s({Tags:["x"],Glowing:1b}))
  end

  # The patch `/data` makes, through the NIF that applies it, against the
  # Elixir reference `EntityTag.apply/2`.
  test "a section patches a mob as the reference does" do
    base =
      fields("""
      {CustomName:"Bob",Tags:["a"],home_radius:4,home_pos:[I;1,2,3],\
      equipment:{head:{id:"minecraft:stone",count:1}},drop_chances:{head:1.0f}}\
      """)

    {:ok, [{record, _}]} = EntityData.made("minecraft:zombie", base, @at, @uuid)
    {:ok, before} = Body.restore(record)
    ref = Native.mob_section_oracle_new()
    {:ok, [_]} = Native.mob_section_insert(ref, [{1, record}], false)

    patches = [
      %{on_ground: true, mob: %{fall_distance: 2.5}},
      %{mob: %{health: 7.0, absorption: 2.0}, velocity: {0.5, 0.0, -0.5}},
      %{clear: [:custom_name, :preserved, :equipment, :drop_chances, :home]}
    ]

    Enum.reduce(patches, before, fn patch, body ->
      assert {:ok, {true, _, _}} = Native.mob_section_patch(ref, 1, patch)
      body = EntityTag.apply(body, patch)
      assert [native] = Native.mob_section_records(ref, [1])
      {:ok, patched} = Body.restore(native)
      keys = [:custom_name, :preserved, :on_ground, :velocity]
      assert Map.take(patched, keys) == Map.take(body, keys)
      assert patched.mob.equipment == body.mob.equipment
      assert patched.mob.drop_chances == body.mob.drop_chances
      assert patched.mob.home == body.mob.home
      assert patched.mob.living.health == body.mob.living.health
      body
    end)

    [record] = Native.mob_section_records(ref, [1])
    refute Map.has_key?(record, :preserved) or Map.has_key?(record, :custom_name)
  end

  test "an entity of a store reads back what was written" do
    {:ok, body} = Body.new("minecraft:oak_boat")
    body = EntityTag.apply(body, %{velocity: {0.0, 1.0, 0.0}})
    record = Store.body_record(body, @uuid, @at)
    assert %{"Motion" => motion, "Pos" => pos} = EntityData.of(record)
    assert NBT.items(motion) == Enum.map([0.0, 1.0, 0.0], &NBT.double/1)
    assert NBT.items(pos) == Enum.map([0.5, 64.0, 0.5], &NBT.double/1)
  end

  test "a block state's tag reads back, by its id alone too; an unknown block is none" do
    for name <- ~w(stone oak_stairs), state = Blocks.default_state(name) do
      assert BlockStateTag.read(BlockStateTag.write(state)) == {:ok, state}
      assert BlockStateTag.read({:string, "minecraft:" <> name}) == {:ok, state}
    end

    assert BlockStateTag.read({:string, "minecraft:no_block"}) == :error
  end

  test "a path's values are bounded: nothing may lie past 512 levels" do
    deep = Enum.reduce(1..512, {:compound, %{}}, fn _, tag -> {:compound, %{"a" => tag}} end)
    assert NbtPath.too_deep?(deep, 0)
    refute NbtPath.too_deep?({:compound, %{"a" => {:int, 1}}}, 0)
    assert {:ok, path} = NbtPath.of("a[0].b")
    tag = {:compound, fields("{a:[{b:3}]}")}
    assert {:ok, [{:int, 3}]} = NbtPath.get(path, tag)
    assert {:error, _} = NbtPath.of("a[")
  end
end
