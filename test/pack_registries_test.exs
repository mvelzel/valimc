defmodule Valimc.PackRegistriesTest do
  @moduledoc """
  Registries out of data packs (VMC-008c1, VMC-008c2): what stops the start, and the elements of a
  pack in play. What vanilla makes of the same files is stage `registry_pack`.
  """
  # The registries in force are the whole server's.
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias Valimc.Commands.{Datapacks, Functions, Source}
  alias Valimc.Commands.Functions.Reader
  alias Valimc.Commands.LootData.Requirements
  alias Valimc.Data.{AiFacts, Environment, Registries, Tags}
  alias Valimc.Menus.Inventory
  alias Valimc.Native
  alias Valimc.Player.GameMode
  alias Valimc.Protocol.{Packets, Wire}
  alias Valimc.Storage.SavedBiomes
  alias Valimc.{TestClient, TestConn, TestPlayer, TestScope, TestWait}
  alias Valimc.World.{Attributes, Blocks, Clock, ClockRecord, Dimension, TagSwap}

  defp pack!(base, files) do
    meta = %{"pack" => %{"description" => "", "min_format" => 129, "max_format" => 129}}

    for {name, form} <- [{"pack.mcmeta", meta} | files] do
      path = Path.join([base, "datapacks/own", name])
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, JSON.encode!(form))
    end
  end

  @tag :tmp_dir
  test "broken elements stop the start and are all named", %{tmp_dir: dir} do
    hide = [%{"namespace" => "minecraft", "path" => "cow_variant/.*"}]

    pack!(dir, [
      {"pack.mcmeta",
       %{
         "pack" => %{"description" => "", "min_format" => 129, "max_format" => 129},
         "filter" => %{"block" => hide}
       }},
      {"data/t/painting_variant/huge.json",
       %{"asset_id" => "t:huge", "width" => 17, "height" => 1}},
      {"data/t/damage_type/odd.json", %{"message_id" => "odd", "scaling" => "always"}},
      {"data/t/damage_type/fine.json",
       %{"message_id" => "fine", "scaling" => "always", "exhaustion" => 0}}
    ])

    %{message: message} = assert_raise RuntimeError, fn -> Datapacks.tags_at_start!(dir) end

    assert message =~ """
           Failed to load registries due to errors
           > Errors in registry minecraft:cow_variant:
           >> Registry must be non-empty: minecraft:cow_variant
           > Errors in registry minecraft:damage_type:
           >> t:odd: Failed to parse t:odd from pack file/own: No key exhaustion in\
           """

    assert message =~ "t:huge: Failed to parse t:huge from pack file/own: Value must be within"
    refute message =~ "fine"
  end

  @tag :tmp_dir
  test "two timelines that mark the same time of a clock stop the start", %{tmp_dir: dir} do
    timeline = &%{"clock" => "minecraft:overworld", "time_markers" => %{&1 => 5}}

    pack!(dir, [
      {"data/t/timeline/lunch.json", timeline.("t:noon")},
      {"data/t/timeline/second.json", timeline.("t:noon")},
      {"data/t/timeline/tea.json", timeline.("t:tea")}
    ])

    %{message: message} = assert_raise RuntimeError, fn -> Datapacks.tags_at_start!(dir) end
    assert message =~ "Errors in registry minecraft:timeline:\n>> t:second: "
    refute message =~ "t:lunch:"
    refute message =~ "t:tea:"
  end

  @tag :tmp_dir
  test "saved chunks keep their biomes when a pack's come and go", %{tmp_dir: dir} do
    id = &Registries.id("minecraft:worldgen/biome", &1)

    biome =
      File.read!("priv/worldgen/biomes.json") |> JSON.decode!() |> Map.fetch!("minecraft:plains")

    violet = Map.put(biome, "effects", %{"water_color" => "#ff0080"})
    pack!(dir, [{"data/minecraft/worldgen/biome/a_violet.json", violet}])
    old = id.("minecraft:desert")
    air = :binary.copy(<<0::16>>, 384)
    {:ok, before} = Native.column_layers_image(air, old)

    biomes = fn image ->
      {:ok, blocks} = Blocks.new({0, 0}, %{}, %{{0, 0} => image})
      {:ok, _states, <<id::16, _::binary>>} = Blocks.dump_column(blocks, {0, 0})
      Registries.name("minecraft:worldgen/biome", id)
    end

    in_force = Tags.in_force()
    tags = Datapacks.tags_at_start!(dir)

    on_exit(fn ->
      Tags.publish(Tags.prepare(in_force))
      SavedBiomes.open!(nil)
    end)

    Tags.publish(Tags.prepare(tags))
    SavedBiomes.open!(dir)
    assert id.("minecraft:a_violet") == 0
    assert id.("minecraft:desert") == old + 1
    assert biomes.(before) == "minecraft:desert"
    {:ok, own} = Native.column_layers_image(air, 0)
    assert biomes.(own) == "minecraft:a_violet"

    # Without the pack the world still knows which it was, and that it is gone.
    Tags.publish(Tags.prepare(in_force))
    log = capture_log(fn -> SavedBiomes.open!(dir) end)
    assert log =~ "minecraft:a_violet"
    assert biomes.(own) == "minecraft:plains"
    assert biomes.(before) == "minecraft:desert"
  end

  @tag :tmp_dir
  test "a pack's sound set is what its blocks sound like", %{tmp_dir: dir} do
    stone = Valimc.Data.Blocks.default_state("stone")
    planks = Valimc.Data.Blocks.default_state("oak_planks")
    plain = AiFacts.place_sound(planks)
    id = &Valimc.Data.BuiltinRegistries.id("minecraft:sound_event", "minecraft:" <> &1)
    refute AiFacts.step_sound(stone).sound == id.("block.wool.step")

    pack!(dir, [
      {"data/minecraft/block_sound_set/stone.json",
       %{
         "volume" => 0.5,
         "pitch" => 2.0,
         "step_sound" => "minecraft:block.wool.step",
         "place_sound" => %{"sound_id" => "t:thump"}
       }}
    ])

    in_force = Tags.in_force()
    on_exit(fn -> Tags.publish(Tags.prepare(in_force)) end)
    Tags.publish(Tags.prepare(Datapacks.tags_at_start!(dir)))

    wool = id.("block.wool.step")
    assert %{sound: ^wool, volume: 0.5, pitch: 2.0} = AiFacts.step_sound(stone)

    assert AiFacts.fall_sound(stone) == nil
    assert {thump, 0.5, 2.0} = AiFacts.place_sound(stone)
    assert Registries.own_sounds(Tags.current())["t:thump"] == thump
    assert AiFacts.place_sound(planks) == plain
  end

  describe "in play" do
    @describetag :tcp

    setup do
      TestPlayer.scope("Registries", {168_000, 1213})
    end

    defp command(ctx, input) do
      source = %{
        Source.rcon()
        | dimension: :overworld,
          position: {ctx.pose.x, ctx.pose.y, ctx.pose.z}
      }

      Valimc.Commands.run(source, input)
      Source.collect(source)
    end

    @tag :capture_log
    test "a pack's elements hurt, hang, play and are told to clients", ctx do
      pack!(ctx.base, [
        {"data/t/damage_type/laser.json",
         %{"message_id" => "t.laser", "scaling" => "never", "exhaustion" => 0}},
        {"data/minecraft/tags/damage_type/is_fire.json", %{"values" => ["t:laser"]}},
        {"data/a/painting_variant/wide.json",
         %{"asset_id" => "a:wide", "width" => 3, "height" => 1}},
        {"data/a/cow_variant/blue.json",
         %{"asset_id" => "a:blue", "baby_asset_id" => "a:blue", "spawn_conditions" => []}},
        {"data/a/jukebox_song/short.json",
         %{
           "sound_event" => %{"sound_id" => "a:tune"},
           "description" => "Tune",
           "length_in_seconds" => 0.5,
           "comparator_output" => 7
         }}
      ])

      # What a start does with them, while other groups run already.
      swap = &TagSwap.commit(TagSwap.prepare(&1), fn -> :ok end)
      swap.(Datapacks.tags_at_start!(ctx.base))
      on_exit(fn -> swap.(Tags.vanilla()) end)

      {_client, _pid} = TestPlayer.login(ctx)
      told = Enum.map_join(Packets.configuration(), fn {_, body} -> IO.iodata_to_binary(body) end)
      assert told =~ "t.laser" and told =~ "minecraft:cactus"
      refute told =~ "death.attack.cactus"

      assert command(ctx, "summon blaze ~ ~2 ~2 {NoAI:1b,Tags:[target]}") =~ "Summoned"
      blaze = "@e[tag=target,limit=1,distance=..9]"
      # A blaze is not hurt by what burns.
      refute command(ctx, "damage #{blaze} 3 t:laser") =~ "Applied"
      assert command(ctx, "damage #{blaze} 3 cactus") =~ "Applied"

      assert command(ctx, "summon cow ~ ~2 ~2 {NoAI:1b,variant:\"a:blue\",Tags:[blue]}") =~
               "Summoned"

      assert command(ctx, "data get entity @e[tag=blue,limit=1,distance=..9] variant") =~ "a:blue"

      command(ctx, "setblock ~4 ~3 ~ stone")
      command(ctx, "summon painting ~4 ~3 ~1 {variant:\"a:wide\",facing:0b,Tags:[wide]}")
      assert command(ctx, "data get entity @e[tag=wide,limit=1,distance=..9] variant") =~ "a:wide"

      command(ctx, "setblock ~5 ~3 ~ jukebox")

      command(
        ctx,
        "item replace block ~5 ~3 ~ container.0 with music_disc_cat[jukebox_playable=\"a:short\"]"
      )

      assert command(ctx, "data get block ~5 ~3 ~ RecordItem") =~ "a:short"
    end

    @tag :capture_log
    test "a pack's clock runs, its timeline marks times and a dimension takes its type", ctx do
      nether = Environment.dimension_type("minecraft:the_nether")

      pack!(ctx.base, [
        {"data/t/world_clock/tide.json", %{}},
        {"data/t/timeline/tides.json",
         %{
           "clock" => "t:tide",
           "period_ticks" => 1000,
           "time_markers" => %{"t:high" => %{"ticks" => 250, "show_in_commands" => true}}
         }},
        {"data/minecraft/dimension_type/the_nether.json", %{nether | "coordinate_scale" => 2.0}}
      ])

      # What a start does with them; the clock's owner runs already and waits meanwhile.
      swap = fn tags ->
        :sys.suspend(Clock)
        TagSwap.commit(TagSwap.prepare(tags), fn -> :ok end)
        Dimension.load!()
        :sys.replace_state(Clock, &%{&1 | data: ClockRecord.known(&1.data)})
        :sys.resume(Clock)
      end

      swap.(Datapacks.tags_at_start!(ctx.base))
      on_exit(fn -> swap.(Tags.vanilla()) end)

      {_client, _pid} = TestPlayer.login(ctx)
      told = Enum.map_join(Packets.configuration(), fn {_, body} -> IO.iodata_to_binary(body) end)
      assert told =~ "t:tide" and told =~ "t:tides"

      command(ctx, "time of t:tide pause")
      command(ctx, "time of t:tide set 1300")
      assert command(ctx, "time of t:tide query time") =~ "1300"
      assert command(ctx, "time of t:tide set t:high") =~ "t:high"
      assert command(ctx, "time of t:tide query time") =~ "2250"
      assert command(ctx, "time of t:tide query t:tides") =~ "250"
      assert command(ctx, "time of overworld set t:high") =~ "t:high"
      refute command(ctx, "time query time") =~ "250"

      assert Dimension.facts(:the_nether).coordinate_scale == 2.0
    end

    @tag :capture_log
    test "a pack's timeline lets monsters burn at night, and loot can ask for it", ctx do
      pack!(ctx.base, [
        {"data/t/timeline/hot.json",
         %{
           "clock" => "overworld",
           "period_ticks" => 100,
           "tracks" => %{
             "gameplay/monsters_burn" => %{"keyframes" => [%{"ticks" => 0, "value" => true}]},
             # They burn where it is light alone.
             "gameplay/sky_light_level" => %{"keyframes" => [%{"ticks" => 0, "value" => 15}]}
           }
         }},
        {"data/minecraft/tags/timeline/in_overworld.json", %{"values" => ["t:hot"]}}
      ])

      check = """
      execute if predicate {type:"environment_attribute_check",\
      attribute:"gameplay/monsters_burn",value:true}
      """

      TestScope.isolate(TestScope.neighborhood(ctx.key), item_simulation: true)
      TestPlayer.save(ctx, ctx.pose, Inventory.new())
      {_client, _pid} = TestPlayer.login(ctx)
      %{clocks: %{"minecraft:overworld" => ticks}} = Attributes.moment(:overworld)
      command(ctx, "time set midnight")
      on_exit(fn -> command(ctx, "time set #{ticks}") end)
      assert command(ctx, String.trim(check)) == "Test failed"

      swap = &TagSwap.commit(TagSwap.prepare(&1), fn -> :ok end)
      swap.(Datapacks.tags_at_start!(ctx.base))
      on_exit(fn -> swap.(Tags.vanilla()) end)
      assert command(ctx, String.trim(check)) == "Test passed"

      assert command(ctx, "summon zombie ~ ~2 ~2 {NoAI:1b,Tags:[hot]}") =~ "Summoned"
      zombie = "@e[tag=hot,limit=1,distance=..9]"

      burns? = fn ->
        case Regex.run(~r/(-?\d+)s/, command(ctx, "data get entity #{zombie} Fire")) do
          [_, ticks] -> String.to_integer(ticks) > 0
          _ -> false
        end
      end

      TestWait.until(burns?)
    end

    @tag :capture_log
    test "a pack's enchantment works on a mob, a player and in `/enchant`", ctx do
      always = &%{"effect" => &1}
      cost = %{"base" => 1, "per_level_above_first" => 1}

      pack!(ctx.base, [
        {"data/t/enchantment/ward.json",
         %{
           "description" => %{"text" => "Ward", "color" => "blue"},
           "supported_items" => ["minecraft:iron_boots"],
           "weight" => 1,
           "max_level" => 3,
           "min_cost" => cost,
           "max_cost" => cost,
           "anvil_cost" => 1,
           "slots" => ["feet"],
           "effects" => %{
             "minecraft:damage_immunity" => [
               %{
                 "effect" => %{},
                 "requirements" => %{
                   "type" => "damage_source_properties",
                   "predicate" => %{"tags" => [%{"id" => "#is_fall", "expected" => true}]}
                 }
               }
             ],
             "minecraft:damage_protection" => [
               always.(%{
                 "type" => "add",
                 "value" => %{"type" => "linear", "base" => 5, "per_level_above_first" => 5}
               })
             ]
           }
         }}
      ])

      swap = &TagSwap.commit(TagSwap.prepare(&1), fn -> :ok end)
      swap.(Datapacks.tags_at_start!(ctx.base))
      on_exit(fn -> swap.(Tags.vanilla()) end)

      {client, _pid} = TestPlayer.login(ctx)
      TestClient.send_packet(client, :play, "player_loaded", <<>>)
      command(ctx, "gamemode survival @p")
      command(ctx, "summon husk ~ ~2 ~2 {NoAI:1b,Tags:[warded],Health:20f}")
      husk = "@e[tag=warded,limit=1,distance=..9]"

      for target <- [husk, "@p"] do
        command(ctx, "item replace entity #{target} weapon.mainhand with iron_boots")
        assert command(ctx, "enchant #{target} t:ward 4") =~ "4 is higher than the maximum"
        assert command(ctx, "enchant #{target} t:ward 2") =~ "Applied enchantment Ward II"

        command(
          ctx,
          "item replace entity #{target} armor.feet from entity #{target} weapon.mainhand"
        )

        refute command(ctx, "damage #{target} 5 fall") =~ "Applied"
        assert command(ctx, "damage #{target} 5 magic") =~ "Applied"
        # Two levels: ten points of 25 are held off.
        assert command(ctx, "data get entity #{target} Health") =~ "17.0f"
      end
    end

    test "a pack's enchantment asks for time, weather, places, scores and teams", ctx do
      TestScope.isolate(TestScope.neighborhood(ctx.key), item_simulation: true)
      cost = %{"base" => 1, "per_level_above_first" => 1}

      spares = fn type, asks ->
        source = %{"tags" => [%{"id" => "#minecraft:is_#{type}", "expected" => true}]}
        source = %{"type" => "damage_source_properties", "predicate" => source}
        %{"effect" => %{}, "requirements" => %{"type" => "all_of", "terms" => [source, asks]}}
      end

      noon = %{"min" => 5000, "max" => 7000}
      scores = %{"points" => %{"min" => %{"type" => "constant", "value" => 3}}}
      here = %{"dimension" => "overworld", "position" => %{"y" => %{"min" => -64}}}

      chance = %{
        "type" => "float_value_check",
        "value" => %{
          "type" => "enchantment_level",
          "amount" => %{"type" => "linear", "base" => 0, "per_level_above_first" => 1}
        },
        "test" => %{"min" => 1.0}
      }

      pack!(ctx.base, [
        {"data/t/enchantment/asker.json",
         %{
           "description" => %{"text" => "Asker"},
           "supported_items" => ["minecraft:iron_boots"],
           "weight" => 1,
           "max_level" => 2,
           "min_cost" => cost,
           "max_cost" => cost,
           "anvil_cost" => 1,
           "slots" => ["feet"],
           "effects" => %{
             "minecraft:attributes" => [
               %{
                 "attribute" => "minecraft:jump_strength",
                 "id" => "t:spring",
                 "amount" => 1.0,
                 "operation" => "add_value"
               }
             ],
             "minecraft:damage_immunity" => [
               spares.("fall", %{
                 "type" => "time_check",
                 "clock" => "overworld",
                 "period" => 24000,
                 "value" => noon
               }),
               spares.("fire", %{
                 "type" => "entity_scores",
                 "entity" => "this",
                 "scores" => scores
               }),
               spares.("lightning", %{
                 "type" => "location_check",
                 "offsetY" => 1,
                 "predicate" => here
               }),
               spares.("explosion", %{"type" => "weather_check", "raining" => true}),
               spares.("drowning", %{
                 "type" => "entity_properties",
                 "entity" => "this",
                 "predicate" => %{"team" => "dry"}
               }),
               spares.("freezing", chance)
             ]
           }
         }}
      ])

      swap = fn tags ->
        prepared = TagSwap.prepare(tags)
        answers = Requirements.prepare(tags)
        TagSwap.commit(prepared, answers)
      end

      swap.(Datapacks.tags_at_start!(ctx.base))
      on_exit(fn -> swap.(Tags.vanilla()) end)

      TestPlayer.save(ctx, ctx.pose, Inventory.new())
      {_client, pid} = TestPlayer.login(ctx)
      command(ctx, "gamemode survival @p")
      command(ctx, "summon husk ~ ~2 ~2 {NoAI:1b,Tags:[asking],Health:20f}")
      command(ctx, "scoreboard objectives add points dummy")
      command(ctx, "team add dry")
      still(ctx)
      husk = "@e[tag=asking,limit=1,distance=..9]"

      # What holds for a mob is asked again within half a second.
      spared = fn target, type, expected ->
        # Each harder than the one before, which counts however soon it follows.
        hurts = fn ->
          harder = Process.put(:harder, Process.get(:harder, 0) + 1) || 0
          command(ctx, "damage #{target} #{1.1 + harder / 1000} #{type}") =~ "Applied"
        end

        assert Enum.any?(1..400, fn _ ->
                 hurts.() != expected or Process.sleep(20) != :ok
               end),
               "#{target} #{type}: spared is not #{expected}"
      end

      for target <- [husk, "@p"] do
        command(ctx, "time set midnight")
        command(ctx, "weather clear")
        boots = "iron_boots[enchantments={\"t:asker\":1}]"
        command(ctx, "item replace entity #{target} armor.feet with #{boots}")
        spared.(target, "lightning_bolt", true)

        changes = [
          {"fall", "time set noon"},
          {"in_fire", "scoreboard players set #{target} points 3"},
          {"explosion", "weather rain"},
          {"drown", "team join dry #{target}"},
          {"freeze",
           String.replace("item replace entity #{target} armor.feet with #{boots}", "1}]", "2}]")}
        ]

        for {type, change} <- changes do
          spared.(target, type, false)
          command(ctx, change)
          spared.(target, type, true)
        end
      end

      player = TestConn.state(pid).player
      assert_in_delta Valimc.Player.Kinetics.attributes(player).jump_strength, 1.42, 1.0e-6
    end

    # The world's time and weather stand still, and are as before when the test ends.
    defp still(ctx) do
      %{clocks: %{"minecraft:overworld" => ticks}} = Attributes.moment(:overworld)
      for rule <- ~w(time weather), do: command(ctx, "gamerule advance_#{rule} false")

      on_exit(fn ->
        command(ctx, "time set #{ticks}")
        command(ctx, "weather clear")
        :sys.replace_state(Clock, &put_in(&1.data.weather.rain_level, 0.0))
        TestWait.until(fn -> not Clock.weather().wet end)
        for rule <- ~w(time weather), do: command(ctx, "gamerule advance_#{rule} true")
      end)
    end

    @tag :capture_log
    test "a pack's dialog opens, and an item with its transformer changes a block", ctx do
      pack!(ctx.base, [
        {"data/t/dialog/hello.json", %{"type" => "notice", "title" => "Hello"}},
        {"data/t/block_transformer/gild.json",
         [%{"block_state_provider" => %{"id" => "minecraft:gold_block"}}]}
      ])

      swap = &TagSwap.commit(TagSwap.prepare(&1), fn -> :ok end)
      swap.(Datapacks.tags_at_start!(ctx.base))
      on_exit(fn -> swap.(Tags.vanilla()) end)

      TestPlayer.save(
        ctx,
        Map.put(ctx.pose, :game_mode, GameMode.new(:survival)),
        Inventory.new()
      )

      {client, _pid} = TestPlayer.login(ctx)
      command(ctx, "dialog show @p t:hello")
      {<<holder, _::binary>>, client} = TestClient.await(client, :play, "show_dialog")
      assert Registries.name("minecraft:dialog", holder - 1) == "t:hello"

      assert command(ctx, "setblock ~1 ~ ~ stone") =~ "Changed"
      command(ctx, ~s(give @p stick[block_transformer="t:gild"]))
      {x, y, z} = {floor(ctx.pose.x) + 1, floor(ctx.pose.y), floor(ctx.pose.z)}

      TestClient.send_packet(client, :play, "use_item_on", [
        Wire.varint(0),
        Wire.position({x, y, z}),
        <<1, 0.5::float-32, 1.0::float-32, 0.5::float-32, 0, 0>>,
        Wire.varint(1)
      ])

      command(ctx, "data get entity @p Health")
      assert command(ctx, "execute if block ~1 ~ ~ gold_block") =~ "passed"
      refute command(ctx, "data get entity @p Inventory") =~ "stick"
    end

    test "what an enchantment does in the world happens around a mob and a player", ctx do
      cost = %{"base" => 1, "per_level_above_first" => 0}
      gold = %{"id" => "minecraft:gold_block"}
      effect = &%{"effect" => &1}

      pack!(ctx.base, [
        {"data/t/enchantment/midas.json",
         %{
           "description" => "Midas",
           "supported_items" => "#minecraft:foot_armor",
           "weight" => 1,
           "max_level" => 1,
           "min_cost" => cost,
           "max_cost" => cost,
           "anvil_cost" => 1,
           "slots" => ["feet"],
           "effects" => %{
             "minecraft:location_changed" => [
               effect.(%{
                 "type" => "replace_block",
                 "offset" => [0, -1, 0],
                 "block_state" => gold,
                 "predicate" => %{"type" => "not", "predicate" => %{"type" => "replaceable"}}
               })
             ],
             "minecraft:post_attack" => [
               %{
                 "enchanted" => "victim",
                 "affected" => "victim",
                 "effect" => %{
                   "type" => "all_of",
                   "effects" => [
                     %{"type" => "run_function", "function" => "t:mark"},
                     %{"type" => "summon_entity", "entity" => "minecraft:armor_stand"}
                   ]
                 },
                 "requirements" => %{
                   "type" => "entity_properties",
                   "entity" => "this",
                   "predicate" => %{
                     "equipment" => %{"feet" => %{"items" => "minecraft:golden_boots"}}
                   }
                 }
               }
             ]
           }
         }}
      ])

      {:ok, mark} = Reader.read("t:mark", "scoreboard players add @s hits 1", 2)
      Functions.publish(%{"t:mark" => mark}, %{})
      swap = &TagSwap.commit(TagSwap.prepare(&1), fn -> :ok end)
      swap.(Datapacks.tags_at_start!(ctx.base))

      on_exit(fn ->
        Functions.publish(%{}, %{})
        swap.(Tags.vanilla())
      end)

      TestScope.isolate(TestScope.neighborhood(ctx.key), item_simulation: true)

      TestPlayer.save(
        ctx,
        Map.put(ctx.pose, :game_mode, GameMode.new(:survival)),
        Inventory.new()
      )

      {client, pid} = TestPlayer.login(ctx)
      command(ctx, "scoreboard objectives add hits dummy")
      command(ctx, "summon zombie ~2 ~ ~ {NoAI:1b,Tags:[midas],Health:20f}")
      zombie = "@e[tag=midas,limit=1,distance=..9]"
      boots = ~s(golden_boots[enchantments={"t:midas":1}])

      gold? = fn who ->
        command(ctx, "execute at #{who} if block ~ ~-1 ~ gold_block") =~ "passed"
      end

      # What a hit does: the function counts it, and a stand comes where it was.
      hit? = fn who ->
        command(ctx, "scoreboard players get #{who} hits") =~ "has 1" and
          command(ctx, "execute at #{who} run kill @e[type=armor_stand,distance=..1]") =~ "Killed"
      end

      command(ctx, "item replace entity #{zombie} armor.feet with #{boots}")
      TestWait.until(fn -> gold?.(zombie) end)
      {body, client} = TestClient.await(client, :play, "add_entity")
      {id, _} = Wire.take_varint(body)
      TestClient.send_packet(client, :play, "attack", Wire.varint(id))
      TestWait.until(fn -> hit?.(zombie) end)

      command(ctx, "item replace entity @p armor.feet with #{boots}")
      TestWait.until(fn -> TestPlayer.tick(pid) && gold?.("@p") end)
      command(ctx, "summon husk ~ ~ ~1.5 {Health:20f}")
      TestWait.until(fn -> TestPlayer.tick(pid) && hit?.("@p") end)
    end
  end
end
