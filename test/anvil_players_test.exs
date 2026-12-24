defmodule Valimc.AnvilPlayersTest do
  @moduledoc """
  Vanilla's player files and world data through an import and an export
  (VMC-055c): what a player becomes, what stays with the kept file, and files
  that hold what no game wrote. `WorldCrossingOracle` compares the round trip
  with vanilla's own.
  """
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog
  alias Valimc.Data.{NBT, UUID}
  alias Valimc.Menus.Inventory
  alias Valimc.Player.{PlayerTag, State, Storage}
  alias Valimc.Storage.Anvil.{Export, Import, Players, WorldData}
  alias Valimc.Storage.Schema
  alias Valimc.World.{ClockRecord, ClockStore, ForcedChunks, RegionStorage, Settings}

  @moduletag :tmp_dir
  @spawn %{dimension: :overworld, position: {5, 70, 6}, yaw: 0.0, pitch: 0.0}
  @uuid <<1::128>>

  defp doubles(values), do: NBT.list(for v <- values, do: NBT.double(v * 1.0))
  defp string(value), do: {:string, value}
  defp item(id, fields \\ %{}), do: {:compound, Map.merge(entry(id), fields)}
  defp entry(id), do: %{"id" => string(id), "count" => {:int, 1}}

  defp vanilla_file(dir, uuid),
    do: Path.join([dir, "players/data", UUID.to_string(uuid) <> ".dat"])

  defp write(path, bytes) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, bytes)
  end

  defp gzip(fields),
    do: NBT.write_compressed({:compound, Map.put(fields, "DataVersion", version())}, :gzip)

  defp version, do: {:int, Schema.data_version()}

  defp players(base) do
    {:ok, players} =
      Storage.reduce(base, %{}, fn {uuid, state}, all -> {:ok, Map.put(all, uuid, state)} end)

    players
  end

  # A player file through the import and out again, with the kept file or not.
  defp cross(dir, fields, kept? \\ true) do
    source = Path.join(dir, "vanilla-world")
    base = Path.join(dir, "valimc")
    write(vanilla_file(source, @uuid), gzip(fields))
    assert %{players: 1, errors: []} = report = Players.import(source, base, @spawn)
    if kept?, do: File.cp_r!(source, Path.join(base, "vanilla"))
    back = Path.join(dir, "back")
    assert Players.export(base, back) == :ok

    {:ok, {:compound, out}} =
      back |> vanilla_file(@uuid) |> File.read!() |> NBT.read_compressed(:gzip)

    %{state: players(base)[@uuid], out: out, report: report}
  end

  defp horse(n, extra \\ %{}) do
    fields = %{
      "id" => string("minecraft:horse"),
      "UUID" => {:int_array, <<n::128>>},
      "Pos" => doubles([600.5, 70, -3.5])
    }

    {:compound, Map.merge(fields, extra)}
  end

  test "each field is where ValiMC has it", %{tmp_dir: dir} do
    effect =
      {:compound,
       %{"id" => string("minecraft:speed"), "amplifier" => {:byte, 1}, "duration" => {:int, 600}}}

    speed =
      {:compound,
       %{
         "id" => string("minecraft:movement_speed"),
         "base" => NBT.double(0.10000000149011612),
         "modifiers" =>
           NBT.list([
             {:compound,
              %{
                "id" => string("minecraft:effect.speed"),
                "amount" => NBT.double(0.4000000059604645),
                "operation" => string("add_multiplied_total")
              }}
           ])
       }}

    %{state: state, out: out} =
      cross(dir, %{
        "Pos" => doubles([1.5, 80.25, -2.5]),
        "Rotation" => NBT.list([NBT.float(45.0), NBT.float(-10.0)]),
        "Dimension" => string("minecraft:the_nether"),
        "Health" => NBT.float(13.0),
        "foodLevel" => {:int, 9},
        "foodSaturationLevel" => NBT.float(3.0),
        "foodExhaustionLevel" => NBT.float(1.5),
        "foodTickTimer" => {:int, 7},
        "XpLevel" => {:int, 12},
        "XpP" => NBT.float(0.5),
        "XpTotal" => {:int, 222},
        "XpSeed" => {:int, 99},
        "playerGameType" => {:int, 1},
        "previousPlayerGameType" => {:int, 0},
        "SelectedItemSlot" => {:int, 3},
        "active_effects" => NBT.list([effect]),
        "attributes" => NBT.list([speed]),
        "Inventory" =>
          NBT.list([
            item("minecraft:stick", %{"Slot" => {:byte, 0}}),
            item("minecraft:bread", %{"Slot" => {:byte, 9}})
          ]),
        "equipment" =>
          {:compound,
           %{"head" => item("minecraft:iron_helmet"), "offhand" => item("minecraft:shield")}},
        "EnderItems" => NBT.list([item("minecraft:apple", %{"Slot" => {:byte, 26}})])
      })

    assert %{x: 1.5, y: 80.25, z: -2.5, yaw: 45.0, pitch: -10.0} = state.pose
    assert state.dimension == :the_nether and state.health.value == 13.0
    assert %{level: 9, saturation: 3.0, exhaustion: 1.5, timer: 7} = state.food
    assert %{level: 12, progress: 0.5, total: 222} = state.progression.experience
    assert state.enchantment_seed == 99
    assert %{current: :creative, previous: :survival} = state.game_mode
    # The hotbar is behind the pack, armor and the off hand have slots of their own.
    assert Enum.sort(Map.keys(state.inventory.slots)) == [5, 9, 36, 45]
    assert state.inventory.selected == 3 and Map.keys(state.ender_items) == [26]
    # The effect puts its modifier on the attribute, so it is not the player's own.
    assert map_size(state.effects) == 1 and state.attributes == %{}
    assert [{:compound, %{"modifiers" => modifiers}}] = NBT.items(out["attributes"])
    assert length(NBT.items(modifiers)) == 1
  end

  test "pearls in flight cross with the player they belong to", %{tmp_dir: dir} do
    uuid = <<9::128>>

    pearl = %{
      "id" => string("minecraft:ender_pearl"),
      "UUID" => {:int_array, uuid},
      "Owner" => {:int_array, @uuid},
      "Pos" => doubles([200.5, 70, -8.25]),
      "Motion" => doubles([0.5, -0.25, 0]),
      "LeftOwner" => {:byte, 1},
      "ender_pearl_dimension" => string("minecraft:the_nether")
    }

    nowhere = Map.put(pearl, "ender_pearl_dimension", string("pack:moon"))
    list = NBT.list([{:compound, pearl}, {:compound, nowhere}])
    fields = %{"Pos" => doubles([1, 80, 1]), "ender_pearls" => list}
    %{state: state, out: out} = cross(dir, fields)

    assert %{^uuid => {:the_nether, %{x: 200.5, velocity: {0.5, -0.25, _}, data: data}}} =
             state.pearls

    assert %{owner: %{uuid: @uuid, player: true}, left_owner: true} = data
    assert [{:compound, back}] = NBT.items(out["ender_pearls"])
    assert Map.take(back, Map.keys(pearl)) == pearl
  end

  test "what ValiMC does not hold comes back from the kept file", %{tmp_dir: dir} do
    pack = item("pack:gem", %{"Slot" => {:byte, 4}})
    covered = item("pack:gem", %{"Slot" => {:byte, 5}})

    fields = %{
      "Pos" => doubles([1, 80, 1]),
      "Inventory" => NBT.list([pack, item("minecraft:stick", %{"Slot" => {:byte, 1}})]),
      "recipeBook" =>
        {:compound,
         %{
           "isGuiOpen" => {:byte, 1},
           "isSmokerFilteringCraftable" => {:byte, 1},
           "recipes" => NBT.list([string("minecraft:stick")]),
           "toBeDisplayed" => NBT.list([string("minecraft:stick"), string("pack:gone")])
         }},
      "abilities" => {:compound, %{"walkSpeed" => NBT.float(0.25), "mayfly" => {:byte, 1}}},
      "last_hurt_by_mob" => {:int_array, @uuid},
      "playerGameType" => {:int, 0},
      "pack:data" => {:int, 5}
    }

    %{state: state, out: out} = cross(dir, fields)
    assert Map.keys(state.inventory.slots) == [37]
    slots = for {:compound, %{"Slot" => slot}} <- NBT.items(out["Inventory"]), do: slot
    assert Enum.sort(slots) == [{:byte, 1}, {:byte, 4}]
    assert out["pack:data"] == {:int, 5}

    assert {:compound, %{"isGuiOpen" => {:byte, 1}, "isSmokerGuiOpen" => {:byte, 0}} = book} =
             out["recipeBook"]

    assert book["isSmokerFilteringCraftable"] == {:byte, 1}
    assert string("minecraft:stick") in NBT.items(book["toBeDisplayed"])
    assert state.recipe_book.settings.smoker == {false, true}
    assert state.recipe_book.new == MapSet.new(["minecraft:stick"])

    assert {:compound, %{"walkSpeed" => {:float, <<0.25::float-32>>}, "mayfly" => {:byte, 0}}} =
             out["abilities"]

    # Walking is at the speed of the abilities, as vanilla has it on loading.
    assert state.attributes["minecraft:movement_speed"].base == 0.25
    refute Map.has_key?(out, "last_hurt_by_mob")

    # A slot ValiMC filled since is ValiMC's.
    kept = Path.join(dir, "valimc/vanilla")
    write(vanilla_file(kept, @uuid), gzip(%{fields | "Inventory" => NBT.list([covered])}))
    base = Path.join(dir, "valimc")
    stick = state.inventory.slots[37]
    inventory = Inventory.put(state.inventory, 41, stick)
    {:ok, bytes} = State.encode(@uuid, %{state | inventory: inventory})
    write(Storage.path(base, @uuid), bytes)
    assert Players.export(base, Path.join(dir, "again")) == :ok

    {:ok, {:compound, again}} =
      Path.join(dir, "again") |> vanilla_file(@uuid) |> File.read!() |> NBT.read_compressed(:gzip)

    names = for {:compound, %{"id" => id}} <- NBT.items(again["Inventory"]), do: id
    assert names == [string("minecraft:stick"), string("minecraft:stick")]
  end

  test "a vehicle and birds come along, one that is not run stays in the world", %{tmp_dir: dir} do
    attach = fn n, tag ->
      {:compound, %{"Attach" => {:int_array, <<n::128>>}, "Entity" => tag}}
    end

    here = %{"Pos" => doubles([600.5, 71, -3.5])}

    ridden = cross(Path.join(dir, "a"), Map.put(here, "RootVehicle", attach.(7, horse(7))), false)
    assert [%{type: "minecraft:horse"}] = ridden.state.root_vehicle

    assert {:compound, %{"Attach" => {:int_array, <<7::128>>}, "Entity" => {:compound, out}}} =
             ridden.out["RootVehicle"]

    assert out["id"] == string("minecraft:horse")

    other = horse(8, %{"id" => string("pack:hovercraft")})
    left = cross(Path.join(dir, "b"), Map.put(here, "RootVehicle", attach.(8, other)))
    assert left.state.root_vehicle == nil
    assert left.report.left == [{:overworld, {600, -4}, other}]
    refute Map.has_key?(left.out, "RootVehicle")
  end

  @odd [
    {:byte, -1},
    {:int, 2_147_483_647},
    {:int, -2_147_483_648},
    {:long, -5},
    {:float, <<0x7FC00000::32>>},
    {:float, <<3.0e38::float-32>>},
    {:double, <<0x7FF0000000000000::64>>},
    {:double, <<-1.0e300::float-64>>},
    {:string, ""},
    {:string, "minecraft:stone"},
    {:int_array, <<1::32>>},
    {:int_array, <<-1::128>>},
    {:list, {:end, []}},
    {:list, {:string, ["pack:x", ""]}},
    {:list, {:compound, [%{}, %{"Slot" => {:int, 3}, "id" => {:int, 1}}]}},
    {:list, {:double, [<<0x7FF8000000000000::64>>, <<0.0::float-64>>, <<0.0::float-64>>]}},
    {:compound, %{}},
    {:compound, %{"dimension" => {:int, 3}, "pos" => {:int_array, <<1::32>>}, "id" => {:int, 1}}}
  ]

  test "whatever a file holds makes a player who can join" do
    :rand.seed(:exsss, {55, 3, 1})

    for n <- 1..3000 do
      names = Enum.take_random(PlayerTag.held(), 1 + rem(n, 40))
      state = PlayerTag.state(Map.new(names, &{&1, Enum.random(@odd)}), @spawn)
      assert {:ok, bytes} = State.encode(@uuid, state)
      assert {:ok, read} = State.decode(bytes, @uuid)
      read = %{read | game_mode: read.game_mode || Valimc.Player.GameMode.new(:survival)}
      assert is_binary(NBT.write_compressed({:compound, PlayerTag.of(read, @uuid)}, :gzip))
    end
  end

  test "a file that does not read is left aside, for the one before it if there is one", %{
    tmp_dir: dir
  } do
    :rand.seed(:exsss, {55, 3, 1})
    source = Path.join(dir, "vanilla-world")
    entities = ~w(RootVehicle ShoulderEntityLeft ShoulderEntityRight)

    for {odd, n} <- Enum.with_index(@odd, 1),
        do: write(vanilla_file(source, <<n::128>>), gzip(Map.new(entities, &{&1, odd})))

    odd = length(@odd)
    [plain, second, newer] = for n <- 1..3, do: <<odd + n::128>>
    write(vanilla_file(source, plain), "no gzip at all")
    write(vanilla_file(source, second), :crypto.strong_rand_bytes(400))
    write(vanilla_file(source, second) <> "_old", gzip(%{"XpLevel" => {:int, 5}}))
    ahead = {:compound, %{"DataVersion" => {:int, 999_999}}}
    write(vanilla_file(source, newer), NBT.write_compressed(ahead, :gzip))
    write(Path.join(source, "players/data/notes.dat"), "mine")
    base = Path.join(dir, "valimc")

    log = capture_log(fn -> send(self(), Players.import(source, base, @spawn)) end)
    assert_received %{players: taken, errors: errors}
    assert taken == odd + 1

    assert Enum.map(errors, &elem(&1, 0)) ==
             for(u <- [newer, plain], do: "players/data/#{UUID.to_string(u)}.dat")

    assert log =~ "left aside"
    found = players(base)
    assert map_size(found) == odd + 1 and found[second].progression.experience.level == 5
    assert Players.export(base, Path.join(dir, "back")) == :ok
  end

  test "world data that does not read is named and left as in a new world", %{tmp_dir: dir} do
    :rand.seed(:exsss, {55, 3, 2})
    data = fn fields -> gzip(%{"data" => {:compound, fields}}) end

    files =
      ~w(data/minecraft/game_rules.dat data/minecraft/weather.dat data/minecraft/world_clocks.dat
      data/minecraft/random_sequences.dat data/minecraft/stopwatches.dat
      data/minecraft/wandering_trader.dat
      dimensions/minecraft/the_nether/data/minecraft/world_border.dat
      dimensions/minecraft/overworld/data/minecraft/chunk_tickets.dat)

    for n <- 1..8 do
      source = Path.join(dir, "vanilla#{n}")
      base = Path.join(dir, "valimc#{n}")
      File.mkdir_p!(base)

      for file <- files do
        names = ~w(minecraft:pvp minecraft:random_tick_speed minecraft:overworld rain_time raining
          sequences stopwatches salt size center_x lerp_target lerp_time tickets warning_blocks
          spawn_delay)

        fields = Map.new(names, &{&1, Enum.random(@odd)})
        write(Path.join(source, file), if(n == 1, do: "no", else: data.(fields)))
      end

      level = Map.new(~w(Time GameType difficulty_settings), &{&1, Enum.random(@odd)})
      errors = WorldData.import(source, base, level, @spawn)
      if n == 1, do: assert(Enum.sort(Enum.map(errors, &elem(&1, 0))) == Enum.sort(files))
      # What it wrote reads, and is exported.
      assert match?({:ok, %{spawn: spawn}} when spawn == @spawn, Settings.read(base))
      assert {:ok, _} = ClockRecord.decode(File.read!(ClockStore.path(base)))
      assert Enum.count(ForcedChunks.read(base, :overworld)) == 0
      assert WorldData.export(base, Path.join(dir, "back#{n}"), nil) == :ok
      assert {:ok, %{"Time" => {:long, _}}} = WorldData.level(base, level)
    end
  end

  test "a world with a dragon fight, a player on what is not run, and broken files", %{
    tmp_dir: dir
  } do
    source = Path.join(dir, "vanilla-world")
    File.mkdir_p!(Path.join(source, "dimensions/minecraft/overworld/region"))
    data = fn fields -> gzip(%{"data" => {:compound, fields}}) end
    region = Path.join(source, "dimensions/minecraft/overworld/entities")
    :ok = Valimc.Storage.Anvil.RegionWriter.write(region, {0, 0}, %{})

    level = %{
      "DataVersion" => version(),
      "Time" => {:long, 4321},
      "spawn" =>
        {:compound,
         %{"dimension" => string("minecraft:overworld"), "pos" => {:int_array, <<0::96>>}}}
    }

    write(
      Path.join(source, "level.dat"),
      NBT.write_compressed({:compound, %{"Data" => {:compound, level}}}, :gzip)
    )

    write(
      Path.join(source, "dimensions/minecraft/the_end/data/minecraft/ender_dragon_fight.dat"),
      data.(%{
        "dragon_killed" => {:byte, 1},
        "previously_killed" => {:byte, 1},
        "needs_state_scanning" => {:byte, 0}
      })
    )

    broken =
      ~w(data/minecraft/scoreboard.dat data/minecraft/scheduled_events.dat
      data/minecraft/custom_boss_events.dat dimensions/minecraft/the_nether/data/minecraft/raids.dat)

    for file <- broken, do: write(Path.join(source, file), "broken")
    hovercraft = horse(8, %{"id" => string("pack:hovercraft")})
    vehicle = {:compound, %{"Attach" => {:int_array, <<8::128>>}, "Entity" => hovercraft}}

    write(
      vanilla_file(source, @uuid),
      gzip(%{"Pos" => doubles([600, 71, -4]), "RootVehicle" => vehicle})
    )

    base = Path.join(dir, "valimc")

    capture_log(fn -> send(self(), Import.run(source, base)) end)
    assert_received {:ok, %{players: 1, errors: errors}}
    assert Enum.sort(for {file, _} <- errors, do: file) == Enum.sort(broken)

    {:ok, %{arena: fight}} = RegionStorage.read(base, :the_end, {0, 0})
    assert fight.killed and fight.previous_kill
    {:ok, record} = ClockRecord.decode(File.read!(ClockStore.path(base)))
    assert record.game_time == 4321

    # It is where it was, and the broken files are again theirs.
    back = Path.join(dir, "back")
    assert {:ok, %{entities: 1}} = Export.run(base, back)

    for file <- broken -- ["data/minecraft/scoreboard.dat"],
        do: assert(File.exists?(Path.join(back, file)))
  end
end
