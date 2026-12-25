defmodule Valimc.M5PersistenceTest do
  @moduledoc """
  The M5 gate's persistence check (VMC-096 item 3), for the entities a
  section owns: tamed and dressed animals, mounts with their gear and
  chests, riders on what they ride, minecarts with their content, maps in
  frames, books in hands, stands, displays and the bosses; and what M6 added,
  a cushion somebody sits on, a spectral arrow, what an ominous trial lets
  fall, a boat on a lead, a mob on the locator bar, glowing, silent and burning,
  and a lodestone's compass. Trials, vaults and brushed blocks have crash and
  move tests of their own.

  The scene is written as vanilla entity data. Each test takes it through
  one way of stopping or moving, and what a vanilla export of the section
  would hold is the same before and after: a crash with the scene only in
  the log, a crash after a checkpoint, a clean shutdown, and a merge into
  another group and a split out of it, each saved from the group that holds
  it. Players' own state is in `Valimc.M4PersistenceTest.Player`, maps, scores
  and advancements in the tests of their files.
  """
  use ExUnit.Case, async: true
  alias Valimc.Entity.Store
  alias Valimc.Storage.Anvil.Entity
  alias Valimc.{TestScope, TestWait, TestWorld}
  alias Valimc.World.{Blocks, Region}

  # `{id, data, passengers}`: each stands in a cell of its own.
  @scene [
    {"wolf",
     ~s({Owner:[I;1,2,3,4],Sitting:1b,CollarColor:4b,Health:31f,attributes:[{id:"minecraft:max_health",base:40d}],equipment:{body:{id:"minecraft:wolf_armor",count:1,components:{"minecraft:damage":9}}},CustomName:"Rex"}),
     []},
    {"cat", ~s({Owner:[I;1,2,3,4],CollarColor:2b,variant:"minecraft:siamese"}), []},
    {"parrot", ~s({Owner:[I;1,2,3,4],Variant:3}), []},
    {"fox",
     ~s({Type:"snow",Trusted:[[I;1,2,3,4]],Sleeping:1b,equipment:{mainhand:{id:"minecraft:emerald",count:1}}}),
     []},
    {"horse",
     ~s({Tame:1b,Owner:[I;1,2,3,4],Temper:40,Variant:515,equipment:{saddle:{id:"minecraft:saddle",count:1},body:{id:"minecraft:diamond_horse_armor",count:1}}}),
     []},
    {"donkey",
     ~s({Tame:1b,ChestedHorse:1b,Items:[{Slot:0b,id:"minecraft:filled_map",count:2,components:{"minecraft:map_id":7}},{Slot:14b,id:"minecraft:arrow",count:64}]}),
     []},
    {"llama",
     ~s({Tame:1b,Strength:5,Variant:2,equipment:{body:{id:"minecraft:red_carpet",count:1}}}), []},
    {"camel", ~s({equipment:{saddle:{id:"minecraft:saddle",count:1}},LastPoseTick:-50L}),
     [{"husk", ~s({equipment:{mainhand:{id:"minecraft:iron_spear",count:1}}}), []}]},
    {"happy_ghast", ~s({equipment:{body:{id:"minecraft:red_harness",count:1}}}), []},
    {"nautilus", ~s({equipment:{saddle:{id:"minecraft:saddle",count:1}}}), []},
    {"chicken", ~s({IsChickenJockey:1b}), [{"zombie", ~s({IsBaby:1b}), []}]},
    {"hoglin", ~s({Age:-20000,IsImmuneToZombification:1b}),
     [{"piglin", ~s({IsBaby:1b,IsImmuneToZombification:1b}), []}]},
    {"bee", ~s({HasNectar:1b,flower_pos:[I;3,64,3],AngerTime:0}), []},
    {"allay", ~s({equipment:{mainhand:{id:"minecraft:cookie",count:1}}}), []},
    {"copper_golem", ~s({weather_state:"exposed"}), []},
    {"warden", ~s({}), []},
    {"wither", ~s({Health:200f,Invul:40}), []},
    {"oak_chest_boat", ~s({Items:[{Slot:3b,id:"minecraft:bread",count:5}]}),
     [{"goat", ~s({IsScreamingGoat:1b,HasLeftHorn:0b}), []}]},
    {"minecart", ~s({}), [{"pig", ~s({}), []}]},
    {"chest_minecart",
     ~s({Items:[{Slot:9b,id:"minecraft:written_book",count:1,components:{"minecraft:written_book_content":{title:{raw:"Log"},author:"Test",pages:[{raw:"one"}]}}}]}),
     []},
    {"hopper_minecart", ~s({Enabled:0b,Items:[{Slot:1b,id:"minecraft:sand",count:8}]}), []},
    {"furnace_minecart", ~s({Fuel:900s,PushX:1.0d,PushZ:0.0d}), []},
    {"tnt_minecart", ~s({fuse:-1}), []},
    {"command_block_minecart", ~s({Command:"say hello"}), []},
    {"item_frame",
     ~s({Facing:0b,ItemRotation:5b,Item:{id:"minecraft:filled_map",count:1,components:{"minecraft:map_id":7}}}),
     []},
    {"cushion", ~s({color:"lime",CustomName:"Mine"}), [{"husk", ~s({IsBaby:1b}), []}]},
    {"painting", ~s({facing:0b,variant:"minecraft:alban"}), []},
    {"armor_stand",
     ~s({ShowArms:1b,Small:1b,equipment:{head:{id:"minecraft:carved_pumpkin",count:1}},Pose:{Head:[10f,0f,0f]}}),
     []},
    {"mannequin",
     ~s({profile:{name:"Alex",properties:[{name:"textures",value:"c2s=",signature:"cw=="}]},pose:"crouching",hidden_layers:["hat"],main_hand:"left",immovable:1b,Invulnerable:1b,description:"A guard",equipment:{head:{id:"minecraft:iron_helmet",count:1}},attributes:[{id:"minecraft:scale",base:2d}]}),
     []},
    {"item_display", ~s({item:{id:"minecraft:clock",count:1},billboard:"center"}), []},
    {"interaction", ~s({width:2f,height:3f,response:1b}), []},
    {"spectral_arrow",
     ~s({Duration:77,Owner:[I;1,2,3,4],inGround:1b,pickup:1b,life:3s,item:{id:"minecraft:spectral_arrow",count:1}}),
     []},
    {"marker", ~s({data:{note:"here"}}), []},
    {"end_crystal", ~s({ShowBottom:0b}), []},
    {"ominous_item_spawner",
     ~s({item:{id:"minecraft:wind_charge",count:1},spawn_item_after_ticks:90L}), []},
    {"birch_boat", ~s({leash:[I;5,63,5]}), []},
    {"cow",
     ~s({Glowing:1b,Silent:1b,Fire:60s,attributes:[{id:"minecraft:waypoint_transmit_range",base:100d}]}),
     []},
    {"tnt", ~s({fuse:55s,owner:[I;1,2,3,4]}), []},
    {"falling_block", ~s({BlockState:"minecraft:red_sand",Time:9}), []},
    {"ender_pearl", ~s({Owner:[I;1,2,3,4]}), []},
    {"item",
     ~s({Item:{id:"minecraft:compass",count:1,components:{"minecraft:lodestone_tracker":{target:{pos:[I;1,2,3],dimension:"minecraft:the_nether"}}}},Age:40s}),
     []}
  ]

  setup do
    nonce = System.unique_integer([:positive])
    a = {93_500 + rem(nonce, 3_333) * 3, 2713}
    b = {elem(a, 0) + 1, elem(a, 1)}
    base = Path.join(System.tmp_dir!(), "valimc-m5-persist-#{nonce}")

    # The test decides what reaches the log and which group holds what.
    TestScope.isolate([a, b],
      world_path: base,
      region_ticks: :manual,
      region_commit_ms: 600_000,
      regionizer: false
    )

    on_exit(fn ->
      for key <- [a, b], {pid, _} <- TestWorld.registered(key) do
        try do
          TestScope.kill(pid)
        catch
          :exit, _ -> :ok
        end
      end

      File.rm_rf(base)
    end)

    {:ok, {pa, _}} = TestWorld.item_owner(a)
    {:ok, ob} = TestWorld.item_owner(b)
    ctx = %{a: a, b: b, base: base, pa: pa, ob: ob}
    # How long players stayed near its chunks (VMC-097j).
    stayed = %{
      {elem(b, 0) * 8, elem(b, 1) * 8} => 7,
      {elem(b, 0) * 8 + 7, elem(b, 1) * 8 + 2} => 3_600_001
    }

    Valimc.TestRegion.replace_section(ob, fn section ->
      Blocks.put_inhabited(section.blocks, stayed)
      section
    end)

    ctx = Map.put(ctx, :stayed, stayed)
    :ok = Region.drop_items(ob, scene(b))
    seen = observed(ctx)
    assert length(seen) == length(@scene)

    # Everything the scene says is in it.
    for {{id, data, _}, {:compound, saved}} <- Enum.zip(@scene, seen) do
      {{:compound, fields}, _} = Valimc.Text.Snbt.parse(Valimc.Text.Reader.new(data))
      assert Map.take(saved, Map.keys(fields)) == fields, "#{id} lost some of its data"
    end

    Map.put(ctx, :seen, seen)
  end

  defp scene({bx, bz}) do
    @scene
    |> Enum.with_index()
    |> Enum.flat_map(fn {entity, i} ->
      at = {bx * 128 + 8.5 + 14 * rem(i, 8), 64.0, bz * 128 + 8.5 + 14 * div(i, 8)}
      {tag, _} = tag(entity, at, i * 16)
      assert {:live, records} = Entity.convert({:compound, tag})
      records
    end)
  end

  defp tag({id, data, passengers}, {x, y, z} = at, n) do
    {{:compound, fields}, _} = Valimc.Text.Snbt.parse(Valimc.Text.Reader.new(data))
    {riders, last} = Enum.map_reduce(passengers, n + 1, &tag(&1, at, &2))

    base = %{
      "id" => {:string, "minecraft:" <> id},
      "UUID" => {:int_array, <<0x5E000 + n::128>>},
      "Pos" => doubles([x, y, z]),
      "Motion" => doubles([0.0, 0.0, 0.0])
    }

    base =
      if riders == [], do: base, else: Map.put(base, "Passengers", {:list, {:compound, riders}})

    {Map.merge(base, fields), last}
  end

  defp doubles(values), do: {:list, {:double, for(v <- values, do: <<v::float-64>>)}}

  # What a vanilla export of the section holds, wherever it is now.
  defp observed(ctx) do
    {:ok, owner} = TestWorld.item_owner(ctx.b)
    store = Valimc.TestRegion.section(owner).entities.store

    store
    |> Store.records()
    |> Entity.tags()
    |> Enum.map(&elem(&1, 1))
    |> Enum.sort_by(fn {:compound, %{"UUID" => uuid}} -> uuid end)
  end

  defp stayed(ctx) do
    {:ok, owner} = TestWorld.item_owner(ctx.b)
    Blocks.inhabited(Valimc.TestRegion.section(owner).blocks)
  end

  defp group(key), do: elem(TestWorld.lookup(key), 0)

  defp flush_and_kill(key) do
    pid = group(key)
    :ok = Region.flush(pid)
    TestScope.kill(pid)
  end

  test "a crash keeps what reached the log", ctx do
    flush_and_kill(ctx.b)
    assert observed(ctx) == ctx.seen
  end

  test "a crash after a checkpoint keeps it", ctx do
    {pid, epoch, _} = TestWorld.lookup(ctx.b)
    :ok = Region.flush(pid)
    send(pid, {:resource, epoch, {:save, :force}})

    TestWait.until(fn ->
      storage = Valimc.TestRegion.section(pid, ctx.b).storage
      storage.checkpointing == nil and storage.seq > 0 and storage.checkpoint_seq == storage.seq
    end)

    TestScope.kill(pid)
    assert observed(ctx) == ctx.seen
    assert stayed(ctx) == ctx.stayed
  end

  test "a clean shutdown keeps everything without a flush", ctx do
    :ok = DynamicSupervisor.terminate_child(Valimc.RegionSupervisor, group(ctx.b))
    assert observed(ctx) == ctx.seen
    assert stayed(ctx) == ctx.stayed
  end

  test "a merge and a split carry the scene, and each group saves it", ctx do
    {pb, _} = ctx.ob
    {:ok, [_]} = Region.hand_over(pb, ctx.pa)
    TestWait.until(fn -> group(ctx.b) == ctx.pa end)
    assert observed(ctx) == ctx.seen
    assert stayed(ctx) == ctx.stayed
    flush_and_kill(ctx.b)
    assert observed(ctx) == ctx.seen

    {:ok, {pa, _}} = TestWorld.owner(ctx.a)
    {:ok, [_]} = Region.hand_over(group(ctx.b), pa)
    TestWait.until(fn -> group(ctx.b) == pa end)
    {:ok, split, [_]} = Region.split(pa, :overworld, [ctx.b])
    TestWait.until(fn -> group(ctx.b) == split end)
    assert observed(ctx) == ctx.seen
    flush_and_kill(ctx.b)
    assert observed(ctx) == ctx.seen
  end
end
