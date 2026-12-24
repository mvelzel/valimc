defmodule Valimc.AnvilCrossingTest do
  @moduledoc """
  A vanilla world's entities through an import and an export (VMC-055b2): riders,
  files that hold what no game wrote, and entities outside their file.
  """
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog
  alias Valimc.Data.{EntityTypes, NBT}
  alias Valimc.Entity.{MobFacts, Store}
  alias Valimc.Native
  alias Valimc.Storage.Anvil.{Entity, Export, Import, RegionFile, RegionWriter}
  alias Valimc.Storage.Schema
  alias Valimc.Text.SavedData
  alias Valimc.World.RegionStorage

  @moduletag :tmp_dir
  @entities "dimensions/minecraft/overworld/entities"

  defp doubles(values), do: {:list, {:double, Enum.map(values, &<<&1 * 1.0::float-64>>)}}

  defp mob(type, n, {x, y, z}, extra \\ %{}) do
    fields = %{
      "id" => {:string, "minecraft:" <> type},
      "UUID" => {:int_array, <<n::128>>},
      "Pos" => doubles([x, y, z])
    }

    {:compound, Map.merge(fields, extra)}
  end

  # A world of vanilla's with these entities, `%{region => %{chunk => [tag]}}`.
  defp world(dir, regions) do
    File.mkdir_p!(Path.join(dir, "dimensions/minecraft/overworld/region"))

    spawn = %{
      "dimension" => {:string, "minecraft:overworld"},
      "pos" => {:int_array, <<0::32, 70::32, 0::32>>}
    }

    level = %{
      "DataVersion" => {:int, Schema.data_version()},
      "spawn" => {:compound, spawn}
    }

    File.write!(
      Path.join(dir, "level.dat"),
      NBT.write_compressed({:compound, %{"Data" => {:compound, level}}}, :gzip)
    )

    for {region, chunks} <- regions do
      chunks =
        Map.new(chunks, fn {{x, z} = chunk, tags} ->
          root = %{
            "DataVersion" => {:int, Schema.data_version()},
            "Position" => {:int_array, <<x::signed-32, z::signed-32>>},
            "Entities" => NBT.list(tags)
          }

          {chunk, IO.iodata_to_binary(NBT.write({:compound, root}))}
        end)

      :ok = RegionWriter.write(Path.join(dir, @entities), region, chunks)
    end

    dir
  end

  defp records(world) do
    {:ok, keys} = RegionStorage.keys(world, :overworld)

    for key <- keys, into: %{} do
      {:ok, stored} = RegionStorage.read(world, :overworld, key)
      {key, stored.items}
    end
  end

  # The entities of an exported world, `%{chunk => [tag]}`.
  defp exported(world) do
    for path <- Path.wildcard(Path.join([world, @entities, "*.mca"])),
        {:ok, chunks} = RegionFile.chunks(path),
        {chunk, {:ok, bytes}} <- chunks,
        {:ok, {:compound, root}} = NBT.read(bytes),
        into: %{},
        do: {chunk, for(tag <- NBT.items(root["Entities"]), do: tag)}
  end

  test "a tree of riders comes apart into records and together again" do
    at = {4.5, 70.0, 4.5}
    stray = mob("stray", 3, {4.5, 72.0, 4.5})
    horse = mob("skeleton_horse", 2, {4.5, 71.0, 4.5}, %{"Passengers" => NBT.list([stray])})
    cow = mob("cow", 4, {4.5, 71.0, 4.5})
    boat = mob("oak_boat", 1, at, %{"Passengers" => NBT.list([horse, cow])})

    assert {:live, [boat, horse, stray, cow] = records} = Entity.convert(boat)
    assert {boat.type, boat.kind} == {"minecraft:oak_boat", :object}
    assert horse.mob.vehicle == boat.uuid and stray.mob.vehicle == horse.uuid
    assert cow.mob.vehicle == boat.uuid

    assert [{{0, 0}, {:compound, %{"Passengers" => riders}} = tag}] = Entity.tags(records)
    assert [{:compound, %{"Passengers" => _}}, {:compound, cow}] = NBT.items(riders)
    refute is_map_key(cow, "Passengers")
    assert Entity.convert(tag) == {:live, records}

    # A rider at its vehicle's place, whatever the save says; none on what
    # takes none, and a tree with one ValiMC does not run stays whole.
    far = mob("cow", 5, {4000.0, 71.0, 4.5})

    assert {:live, [_, %{x: 4.5, y: 71.0}]} =
             Entity.convert(mob("pig", 6, at, %{"Passengers" => NBT.list([far])}))

    for {vehicle, rider} <- [
          {"chest_minecart", cow},
          {"cow", elem(mob("oak_boat", 7, at), 1)},
          {"oak_boat", elem(mob("giant_rat", 7, at), 1)}
        ] do
      riders = %{"Passengers" => NBT.list([{:compound, rider}])}
      assert Entity.convert(mob(vehicle, 8, at, riders)) == :preserve
    end
  end

  test "a villager without gossip says so, and one told not to pick up stays so" do
    # As vanilla saves them; only a command tells a villager not to pick up.
    told = mob("villager", 5, {1.5, 70, 1.5}, %{"CanPickUpLoot" => {:byte, 0}})
    assert {:live, [record]} = Entity.convert(told)
    assert [{_, {:compound, out}}] = Entity.tags([record])
    assert out["CanPickUpLoot"] == {:byte, 0}
    assert NBT.items(out["Gossips"]) == []

    assert {:live, [record]} =
             Entity.convert(mob("villager", 6, {1.5, 70, 1.5}, %{"CanPickUpLoot" => {:byte, 1}}))

    assert [{_, {:compound, %{"CanPickUpLoot" => {:byte, 1}}}}] = Entity.tags([record])
  end

  test "entities lie where they stand, once each, whatever file has them", %{tmp_dir: dir} do
    stray = mob("cow", 1, {600.0, 70.0, 8.0})
    rider = %{"Passengers" => NBT.list([mob("zombie", 3, {-1.0, 71.0, 8.0})])}

    source =
      world(Path.join(dir, "vanilla"), %{
        {0, 0} => %{
          {0, 0} => [
            stray,
            mob("pig", 2, {8.0, 70.0, 8.0}),
            mob("sheep", 2, {8.0, 70.0, 8.0}),
            mob("chicken", 4, {-1.0, 70.0, 8.0}, rider),
            mob("area_effect_cloud", 5, {600.0, 70.0, 8.0})
          ]
        }
      })

    imported = Path.join(dir, "valimc")
    assert {:ok, report} = Import.run(source, imported)
    assert %{error_count: 0, contents: %{entities: 4, entities_preserved: 1}} = report
    assert report.regions == 3 and report.milliseconds >= 0
    refute File.exists?(Path.join(imported, "import.tmp"))

    types = fn records -> records |> Enum.map(& &1.type) |> Enum.sort() end

    assert Map.new(records(imported), fn {key, found} -> {key, types.(found)} end) == %{
             {0, 0} => ["minecraft:pig"],
             {4, 0} => ["minecraft:cow"],
             {-1, 0} => ["minecraft:chicken", "minecraft:zombie"]
           }

    back = Path.join(dir, "back")
    assert {:ok, %{entities: 4}} = Export.run(imported, back)

    ids =
      Map.new(exported(back), fn {chunk, tags} ->
        {chunk, for({:compound, %{"id" => {:string, id}}} <- tags, do: id)}
      end)

    assert ids == %{
             {0, 0} => ["minecraft:pig", "minecraft:area_effect_cloud"],
             {37, 0} => ["minecraft:cow"],
             {-1, 0} => ["minecraft:chicken"]
           }
  end

  # Values no name of an entity expects, and some at the edge of what one does.
  @odd [
    {:byte, -128},
    {:short, 32_767},
    {:int, -2_147_483_648},
    {:int, 2_147_483_647},
    {:long, 9_223_372_036_854_775_807},
    {:float, <<0x7FC00000::32>>},
    {:float, <<0x7F800000::32>>},
    {:double, <<0xFFF0000000000000::64>>},
    {:double, <<1.0e300::float-64>>},
    {:string, ""},
    {:string, "minecraft:nothing"},
    {:int_array, <<>>},
    {:int_array, <<-1::128>>},
    {:int_array, <<-1::96>>},
    {:list, {:end, []}},
    {:list, {:int, [1]}},
    {:list, {:compound, [%{}]}},
    {:list, {:double, [<<0x7FF8000000000000::64>>, <<0.0::float-64>>, <<0.0::float-64>>]}},
    {:compound, %{}},
    {:compound, %{"id" => {:int, 3}, "UUID" => {:int_array, <<1::32>>}, "memories" => {:int, 1}}}
  ]

  test "no entity stops an import, and none is lost without a word", %{tmp_dir: dir} do
    :rand.seed(:exsss, {55, 2, 1})

    types =
      for n <- EntityTypes.names(),
          n != "minecraft:player",
          do: String.trim_leading(n, "minecraft:")

    tags =
      for {type, i} <- Enum.with_index(types), k <- 0..5 do
        names = Enum.to_list(SavedData.entity("minecraft:" <> type).names)
        odd = Map.new(Enum.take_random(names, 1 + 3 * k), &{&1, Enum.random(@odd)})
        mob(type, 1 + i * 6 + k, {rem(i, 500) + 0.5, 70.0, k + 0.5}, odd)
      end

    broken = [
      {:compound, %{}},
      {:compound, %{"id" => {:int, 5}}},
      mob("no_such_thing", 1, {0.0, 0.0, 0.0}),
      mob("cow", 9001, {1.0e300, 70.0, 0.0}),
      mob("cow", 9002, {0.0, -1.0e300, 0.0}),
      {:compound, Map.delete(elem(mob("cow", 9003, {0.0, 0.0, 0.0}), 1), "UUID")},
      mob("cow", 9004, {0.0, 0.0, 0.0}, %{"Passengers" => {:string, "me"}})
    ]

    source = world(Path.join(dir, "vanilla"), %{{0, 0} => %{{0, 0} => broken ++ tags}})
    # A region file and a chunk that hold no such thing.
    File.write!(Path.join([source, @entities, "r.5.5.mca"]), :crypto.strong_rand_bytes(9000))

    :ok =
      RegionWriter.write(Path.join(source, @entities), {6, 6}, %{{192, 192} => <<10, 0, 0, 1>>})

    imported = Path.join(dir, "valimc")

    log =
      capture_log(fn ->
        assert {:ok, report} = Import.run(source, imported)
        send(self(), report)
      end)

    assert_received %{contents: contents, error_count: errors, errors: listed}
    # `NBT.list` keeps one compound per entity: each is live or kept.
    assert contents.entities + contents.entities_preserved == length(broken ++ tags)
    assert contents.entities > 100 and contents.entities_preserved > length(broken)
    assert errors >= 1 and Enum.all?(listed, &is_tuple/1)
    assert Enum.any?(listed, &match?({_, {:unreadable_entity, _}}, &1))
    assert log =~ "kept aside for an export"

    # What is live a region takes, and its mobs' core too.
    MobFacts.install!()

    for {key, found} <- records(imported) do
      assert {:ok, _store} = Store.restore(key, found)
      for %{kind: :mob} = record <- found, do: assert({:ok, _} = Native.mob_section_row(record))
    end

    # And everything comes out again.
    assert {:ok, %{entities: n}} = Export.run(imported, Path.join(dir, "back"))
    assert n == contents.entities + contents.entities_preserved
  end
end
