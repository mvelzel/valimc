defmodule Valimc.WorldSettingsTest do
  @moduledoc """
  The world's durable settings and its generation spec (VMC-077a): settings are
  written crash-safely before they are published; `world.json` is read once and
  a failure to read it is an error, never flat terrain.
  """
  use ExUnit.Case, async: true
  alias Valimc.World.{Settings, Spec}

  @moduletag :tmp_dir

  test "a private owner saves each change before publishing it", %{tmp_dir: dir} do
    {:ok, owner} = Settings.start_link(dir: dir, name: nil)
    assert Settings.read(dir) == {:ok, %{}}

    spawn = %{dimension: :the_nether, position: {-12, 78, 300}, yaw: 90.0, pitch: 12.5}
    assert Settings.put(owner, spawn: spawn, default_game_mode: :survival) == :ok
    assert Settings.put(owner, default_game_mode: :survival) == :unchanged
    assert Settings.read(dir) == {:ok, %{spawn: spawn, default_game_mode: :survival}}

    # A restarted owner reads what was saved; nothing else was written beside it.
    GenServer.stop(owner)
    {:ok, owner} = Settings.start_link(dir: dir, name: nil)
    assert Settings.put(owner, white_list: true, idle_timeout: 5) == :ok
    assert File.ls!(dir) == ["settings.json"]

    assert {:ok, %{white_list: true, idle_timeout: 5, spawn: ^spawn}} = Settings.read(dir)
  end

  test "a failed write changes nothing", %{tmp_dir: dir} do
    {:ok, owner} = Settings.start_link(dir: Path.join(dir, "world"), name: nil)
    # The world directory cannot be created where a file stands.
    File.write!(Path.join(dir, "world"), "")
    assert {:error, _} = Settings.put(owner, default_game_mode: :adventure)
    # Still not adventure: the owner tries again rather than answering `:unchanged`.
    assert {:error, _} = Settings.put(owner, default_game_mode: :adventure)
  end

  test "unreadable settings and old formats are refused", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "settings.json"), ~s({"default_game_mode": "hardcore"}))
    assert {:error, {:invalid_settings, _}} = Settings.read(dir)
    Process.flag(:trap_exit, true)

    assert {:error, {:settings_unavailable, {:invalid_settings, _}}} =
             Settings.start_link(dir: dir, name: nil)

    File.rm!(Path.join(dir, "settings.json"))
    File.write!(Path.join(dir, "admin-settings.json"), ~s({"white-list": true}))
    assert {:error, {:settings_format_too_old, _}} = Settings.read(dir)
  end

  test "every 26.3 game rule comes from the generated facts with its type, default and bounds (VMC-006d)" do
    alias Valimc.World.GameRules
    assert length(GameRules.names()) == 58
    # Vanilla's default, which the old hand table had as true.
    assert GameRules.default(:tnt_explosion_drop_decay) == false
    assert GameRules.default(:random_tick_speed) == 3

    assert GameRules.spec(:max_snow_accumulation_height) == %{
             type: :int,
             default: 1,
             min: 0,
             max: 8
           }

    assert GameRules.find("minecraft:keep_inventory") == :keep_inventory
    assert GameRules.find("other:keep_inventory") == nil

    assert GameRules.parse(:keep_inventory, "true") == {:ok, true}
    assert GameRules.parse(:keep_inventory, "TRUE") == :error
    assert GameRules.parse(:random_tick_speed, "007") == {:ok, 7}
    assert GameRules.parse(:random_tick_speed, "-1") == :error
    assert GameRules.parse(:fire_spread_radius_around_player, "-1") == {:ok, -1}
    assert GameRules.parse(:max_snow_accumulation_height, "9") == :error
    assert GameRules.parse(:random_tick_speed, "2147483648") == :error
    assert GameRules.parse(:random_tick_speed, "1 ") == :error
    assert GameRules.command_result(80) == 80 and GameRules.command_result(true) == 1
  end

  test "stored game rules keep their type and bounds; the clock's are not kept here", %{
    tmp_dir: dir
  } do
    {:ok, owner} = Settings.start_link(dir: dir, name: nil)
    assert Settings.put_rule(owner, :random_tick_speed, 40) == :ok
    assert Settings.put_rule(owner, :keep_inventory, true) == :ok
    assert Settings.put_rule(owner, :keep_inventory, true) == :unchanged

    assert Settings.read(dir) ==
             {:ok, %{game_rules: %{random_tick_speed: 40, keep_inventory: true}}}

    for rules <- [
          ~s({"advance_time": false}),
          ~s({"max_snow_accumulation_height": 9}),
          ~s({"keep_inventory": 1}),
          ~s({"no_such_rule": true})
        ] do
      File.write!(Path.join(dir, "settings.json"), ~s({"game_rules": #{rules}}))
      assert {:error, {:invalid_settings, _}} = Settings.read(dir), rules
    end
  end

  test "world.json is read once; a broken one is an error, never flat", %{tmp_dir: dir} do
    # No world.json: ValiMC's flat profile.
    assert {:ok, %Spec{generator: :flat} = flat} = Spec.load(dir)
    assert Spec.generation(flat, :overworld) == nil
    assert {:ok, %{noise_settings: "minecraft:nether"}} = Spec.generation(flat, :the_nether)

    :ok = Spec.write(dir, %{"type" => "vanilla", "seed" => 5, "features" => true})
    assert {:ok, %Spec{generator: :vanilla, seed: 5} = vanilla} = Spec.load(dir)
    assert {:ok, %{kind: :noise, seed: 5}} = Spec.generation(vanilla, :overworld)
    assert Spec.decorated?(vanilla, :overworld) and Spec.decorated?(vanilla, :the_end)

    File.write!(Spec.path(dir), ~s({"generator": {"type": "vanilla", "seed"))
    assert {:error, {:invalid_world_metadata, _}} = Spec.load(dir)
    assert catch_exit(Spec.fetch(dir)) |> elem(0) == :world_unavailable

    # A world.json from before VMC-077a keeps the spawn; it is not migrated.
    File.write!(Spec.path(dir), ~s({"spawn": [0, 64, 0], "generator": {"type": "flat"}}))
    assert {:error, {:world_format_too_old, _}} = Spec.load(dir)

    File.rm!(Spec.path(dir))
    File.mkdir!(Spec.path(dir))
    assert {:error, {:world_metadata_unreadable, _, :eisdir}} = Spec.load(dir)
  end
end

defmodule Valimc.WorldSettingsTest.Serial do
  @moduledoc "Commands that change the running world's settings or read every region."
  # The spawn, the default game mode and the region registry are global.
  use ExUnit.Case, async: false
  alias Valimc.Commands.Source
  alias Valimc.World.{Settings, Spawn}

  # An RCON source in `dimension`: its collected output is the command's feedback text.
  defp run(dimension, input) do
    source = %{Source.rcon() | dimension: dimension}
    Valimc.Commands.run(source, input)
    Source.collect(source)
  end

  test "gamerule mob_griefing is stored with the world's settings (VMC-085)" do
    rules = Settings.get(:game_rules)
    on_exit(fn -> Settings.put(game_rules: rules) end)

    assert run(:overworld, "gamerule mob_griefing") =~ "mob_griefing is currently set to true"
    assert run(:overworld, "gamerule minecraft:mob_griefing false") =~ "is now set to false"
    assert Valimc.World.GameRules.get(:mob_griefing) == false
    assert Settings.get(:game_rules) == Map.put(rules, :mob_griefing, false)
    assert run(:overworld, "gamerule mob_griefing false") =~ "is already set to false"
  end

  test "gamerule runs every rule; integer rules answer their value within bounds (VMC-006d)" do
    rules = Settings.get(:game_rules)
    on_exit(fn -> Settings.put(game_rules: rules) end)

    for rule <- Valimc.World.GameRules.names() do
      assert run(:overworld, "gamerule #{rule}") =~ "#{rule} is currently set to", "#{rule}"
    end

    assert run(:overworld, "gamerule random_tick_speed 0") =~ "random_tick_speed is now set to 0"
    assert Valimc.World.GameRules.get(:random_tick_speed) == 0
    assert run(:overworld, "gamerule random_tick_speed -1") =~ "must not be less than 0"
    assert run(:overworld, "gamerule max_snow_accumulation_height 9") =~ "must not be more than 8"
    assert run(:overworld, "gamerule keep_inventory true") =~ "keep_inventory is now set to true"

    assert Settings.get(:game_rules) |> Map.take([:random_tick_speed, :keep_inventory]) ==
             %{random_tick_speed: 0, keep_inventory: true}
  end

  test "execute in and positioned change the source the command after run sees (VMC-083)" do
    previous = Settings.get(:spawn)
    on_exit(fn -> Settings.put(spawn: previous) end)

    run(:overworld, "execute in minecraft:the_nether positioned 5 80 6 run setworldspawn ~ ~1 ~")
    assert Spawn.dimension() == :the_nether
    assert Spawn.position() == {5, 81, 6}
    assert run(:overworld, "execute in minecraft:nowhere run seed") =~ "nowhere"
    assert run(:overworld, "execute in minecraft:the_end") =~ "Unknown or incomplete"

    assert run(:overworld, "item replace entity @s nowhere.1 with stone") =~
             "in registry 'minecraft:slot_source'"
  end

  test "setworldspawn keeps the executing dimension and pitch; defaultgamemode persists" do
    previous = Settings.get(:spawn)
    mode = Settings.get(:default_game_mode)
    on_exit(fn -> Settings.put(spawn: previous, default_game_mode: mode) end)

    log = run(:the_nether, "setworldspawn 1 70 2 90 10")
    assert log =~ "minecraft:the_nether"
    assert Spawn.dimension() == :the_nether
    assert {Spawn.position(), Spawn.yaw(), Spawn.pitch()} == {{1, 70, 2}, 90.0, 10.0}
    assert Source.console().dimension == :the_nether

    run(:overworld, "defaultgamemode adventure")
    assert Settings.get(:default_game_mode) == :adventure
  end

  test "save-all from the Nether saves every dimension's regions and starts none" do
    {overworld, nether} = {{-31_001, 9}, {-31_002, 9}}
    {:ok, _} = Valimc.TestWorld.owner(overworld)

    {:ok, _} =
      Valimc.World.Dimension.within(:the_nether, fn -> Valimc.TestWorld.owner(nether) end)

    scoped = [
      Valimc.TestWorld.section(overworld),
      Valimc.Data.Grid.section(:the_nether, nether, :section)
    ]

    on_exit(fn ->
      for key <- scoped,
          {pid, _} <- Valimc.TestWorld.registered(key),
          do: Valimc.TestScope.kill(pid)
    end)

    before = Registry.select(Valimc.RegionRegistry, [{{:"$1", :_, :_}, [], [:"$1"]}])
    assert run(:the_nether, "save-all flush") =~ "Saved the game"
    after_save = Registry.select(Valimc.RegionRegistry, [{{:"$1", :_, :_}, [], [:"$1"]}])
    assert Enum.sort(after_save) == Enum.sort(before)

    owners = Valimc.Commands.Server.owners() |> Enum.map(&elem(&1, 0)) |> MapSet.new()

    for key <- scoped,
        [{pid, _}] = Valimc.TestWorld.registered(key),
        do: assert(MapSet.member?(owners, pid))
  end

  test "locate searches the executing dimension's generator" do
    # ValiMC's flat profile has no overworld structures, but its Nether has fortresses.
    assert run(:overworld, "locate structure minecraft:fortress") =~ "flat preview"

    assert run(:the_nether, "locate structure minecraft:fortress") =~
             "The nearest minecraft:fortress"
  end
end
