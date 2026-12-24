defmodule Valimc.DisplayTest do
  @moduledoc """
  Displays, interactions and markers in an owner (VMC-051c3): summoned,
  changed, saved, handed over, and met by nothing. Their data is checked
  against vanilla by `scripts/check_displays.exs`.
  """
  use ExUnit.Case, async: true
  alias Valimc.Commands
  alias Valimc.Data.{Blocks, NBT}
  alias Valimc.Entity.{Body, Creation, Display, Store}
  alias Valimc.Storage.Anvil
  alias Valimc.TestScope
  alias Valimc.World.Region

  setup do
    nonce = System.unique_integer([:positive])
    key = {121_000 + rem(nonce, 333) * 3, 3400}
    base = Path.join(System.tmp_dir!(), "valimc-display-#{nonce}")
    east = {elem(key, 0) + 1, 3400}
    scopes = [key, east]
    TestScope.isolate(scopes, world_path: base, item_simulation: true, region_ticks: :manual)

    on_exit(fn ->
      for key <- scopes, {pid, _} <- Valimc.TestWorld.registered(key), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    {:ok, owner} = Valimc.TestWorld.owner(key)
    {rx, rz} = key
    :ok = TestScope.simulate(owner, key)
    %{key: key, east: east, owner: owner, x: rx * 128 + 40, z: rz * 128 + 40}
  end

  defp entries(owner),
    do:
      for(
        {_, %{body: %Body{}} = entry} <- Valimc.TestRegion.section(owner).entities.store.entries,
        do: entry
      )

  defp only(owner), do: owner |> entries() |> hd()

  defp summon(ctx, type, tags) do
    at = {ctx.x + 0.5, 70.0, ctx.z + 0.5}
    {:ok, [{record, nil}]} = Creation.summoned("minecraft:" <> type, tags, at)
    :ok = Region.drop_items(ctx.owner, [record])
    record
  end

  defp run(ctx) do
    source = %{
      Commands.Source.rcon()
      | dimension: :overworld,
        position: {ctx.x + 0.5, 70.0, ctx.z + 0.5}
    }

    fn input ->
      Commands.run(source, input)
      Commands.Source.collect(source)
    end
  end

  test "commands make them, resolve a text and start an interpolation at each load", ctx do
    run = run(ctx)

    assert run.(
             ~s(summon text_display ~ ~ ~ {Tags:["shown"],text:{selector:"@s"},CustomName:"Sign",) <>
               "start_interpolation:3,interpolation_duration:10}"
           ) =~ "Summoned new Sign"

    [%{body: %{data: data}}] = entries(ctx.owner)
    assert data.text != {:string, ""} and data.start == 3 and data.duration == 10
    assert Valimc.Text.Render.string(Valimc.Text.compound(data.text)) == "Sign"
    here = "@e[type=text_display,distance=..2,limit=1]"
    assert run.("data merge entity #{here} {start_interpolation:0,view_range:2f}") =~ "Modified"
    [%{body: %{data: later} = body}] = entries(ctx.owner)
    assert %{start: 0, loads: 1, view_range: 2.0, duration: 10} = later
    assert later.text == data.text

    # Sent again though 0 is what it was made with.
    assert {:display_start, {0, 1}, {0, 1}} in Display.values(body)
    assert run.("data merge entity #{here} {start_interpolation:2}") =~ "Modified"
    [%{body: body}] = entries(ctx.owner)
    assert {:display_start, {2, 2}, {0, 0}} in Display.values(body)

    # A text that is none leaves the one it had; one that is gone too.
    assert run.("data remove entity #{here} text") =~ "Modified"
    assert run.("data modify entity #{here} text set value {selector:\"@x\"}") =~ "Modified"
    [%{body: %{data: %{text: text}}}] = entries(ctx.owner)
    assert text == data.text

    assert run.("summon marker ~ ~ ~ {data:{a:1}}") =~ "Summoned new Marker"
    assert run.("data get entity @e[type=marker,distance=..2,limit=1] data.a") =~ "1"
    assert run.("kill @e[distance=..2]") =~ "Killed 2 entities"
    assert entries(ctx.owner) == []
  end

  test "a light, an item and an attack are taken away again", ctx do
    run = run(ctx)
    sky = ~s({brightness:{sky:3,block:4},item:{id:"minecraft:stone"}})
    run.("summon item_display ~ ~ ~ " <> sky)
    assert %{brightness: {4, 3}, item: %{count: 1}} = only(ctx.owner).body.data
    here = "@e[type=item_display,distance=..2,limit=1]"
    run.("data remove entity #{here} brightness")
    run.("data remove entity #{here} item")
    assert %{brightness: nil, item: nil} = only(ctx.owner).body.data
    assert run.("item replace entity #{here} contents with dirt 5") =~ "Replaced 1 slot"
    assert %{item: %{count: 5}} = only(ctx.owner).body.data
    assert run.("item replace entity #{here} weapon with dirt") =~ "does not have slot weapon"
    assert run.("item replace entity #{here} container.0 with air") =~ "Replaced"
    assert %{item: nil} = only(ctx.owner).body.data
  end

  test "nothing pushes, hurts or feels one, and none falls", ctx do
    for type <- ~w(block_display interaction marker), do: summon(ctx, type, %{})
    before = for e <- entries(ctx.owner), do: {e.entity, e.body.data}

    for entry <- entries(ctx.owner) do
      hit = %{source: Valimc.Living.DamageSource.new(:player_attack), amount: 100.0}
      hit = Map.put(hit, :attacker, nil)
      refute match?({:ok, %{hurt: true}}, Region.hurt_entity(ctx.owner, entry.entity.uuid, hit))
      assert Valimc.Blocks.Redstone.entity_box(entry) == nil
      area = {ctx.x, 69.0, ctx.z, ctx.x + 1.0, 72.0, ctx.z + 1.0}
      refute Valimc.Entity.Displacement.meets?(entry, area)
    end

    tnt = Body.primed_tnt(1)
    tnt = Store.body_record(tnt, <<8::128>>, {ctx.x + 1.5, 70.0, ctx.z + 0.5})
    :ok = Region.drop_items(ctx.owner, [tnt])
    {:ok, _} = Region.step(ctx.owner, 40)
    assert before == for(e <- entries(ctx.owner), do: {e.entity, e.body.data})
  end

  test "an interaction has the box its data says, and remembers who touched it", ctx do
    summon(ctx, "interaction", %{"width" => NBT.float(3.0), "height" => NBT.float(0.5)})
    %{entity: %{uuid: uuid}, body: body} = only(ctx.owner)

    assert Body.box(body, {ctx.x + 0.5, 70.0, ctx.z + 0.5}) ==
             {ctx.x - 1.0, 70.0, ctx.z - 1.0, ctx.x + 2.0, 70.5, ctx.z + 2.0}

    assert {:ok, false} = Region.touch_entity(ctx.owner, uuid, :attack, <<5::128>>)
    assert {:ok, false} = Region.touch_entity(ctx.owner, uuid, :interaction, <<6::128>>)
    {:ok, %{^uuid => read}} = Region.entity_data(ctx.owner, [uuid])
    assert {:compound, %{"player" => {:int_array, <<5::128>>}}} = read["attack"]
    assert {:compound, %{"player" => {:int_array, <<6::128>>}}} = read["interaction"]
    assert {:ok, _} = Region.put_entity_data(ctx.owner, uuid, read, Map.delete(read, "attack"))
    assert %{attack: nil, interaction: {<<6::128>>, _}} = only(ctx.owner).body.data
    summon(ctx, "marker", %{})
    marker = Enum.find(entries(ctx.owner), &(&1.body.type == "minecraft:marker"))

    assert {:error, _} =
             Region.touch_entity(ctx.owner, marker.entity.uuid, :attack, <<5::128>>)
  end

  test "they come back from their log, over a group line, and from a world file", ctx do
    state = Blocks.default_state("stone")
    block = %{"block_state" => {:string, "minecraft:stone"}, "Glowing" => {:byte, 1}}
    summon(ctx, "block_display", block)
    :ok = Region.flush(elem(ctx.owner, 0))
    TestScope.kill(elem(ctx.owner, 0))
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    %{entity: e, body: body} = entry = only(owner)
    assert body.data.block_state == state and Body.still?(body.type)
    assert {:shared_flags, 0x40, 0} in Body.values(body)

    record = Store.record(entry)
    tag = compound(record)
    assert {:live, [^record]} = Anvil.Entity.convert(tag)

    {:ok, other} = Valimc.TestWorld.owner(ctx.east)
    :ok = Region.move_entity(owner, e.uuid, {e.x + 100, 72.0, e.z}, {90.0, 0.0})
    Valimc.TestWait.until(fn -> entries(owner) == [] and entries(other) != [] end)
    assert %{entity: %{uuid: uuid, y: 72.0}, body: %{yaw: 90.0, data: data}} = only(other)
    assert uuid == e.uuid and data == body.data
  end

  # What an export writes of `record`.
  defp compound(record) do
    [{_chunk, tag}] = Valimc.Storage.Anvil.Entity.tags([record])
    tag
  end
end

defmodule Valimc.DisplayConnectionTest do
  use ExUnit.Case, async: false
  @moduletag :tcp
  alias Valimc.Commands
  alias Valimc.Data.EntityTypes
  alias Valimc.Menus.Inventory
  alias Valimc.Protocol.{PackedVelocity, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.TestPlayer

  test "a player sees a display, never a marker, and an interaction knows who touched it" do
    ctx = TestPlayer.scope("Toucher", {161_012, 2101}, survival: {2, false})

    player =
      Map.merge(ctx.pose, %{
        game_mode: Valimc.Player.GameMode.new(:survival),
        abilities: Valimc.Player.Abilities.for_mode(:survival),
        living: %Valimc.Living{health: %Valimc.Living.Health{value: 20.0}},
        motion: %Valimc.Player.Motion{},
        food: %Valimc.Player.Food{}
      })

    TestPlayer.save(ctx, player, %Inventory{slots: %{}})
    {client, _pid} = TestPlayer.login(ctx)

    source = %{
      Commands.Source.rcon()
      | dimension: :overworld,
        position: {ctx.pose.x + 2, ctx.pose.y, ctx.pose.z}
    }

    run = fn input ->
      Commands.run(source, input)
      Commands.Source.collect(source)
    end

    assert run.("summon marker") =~ "Marker"
    assert run.("summon interaction ~ ~ ~ {width:.5f,height:2f}") =~ "Interaction"
    {spawn, client} = Client.await(client, :play, "add_entity")
    {id, <<_uuid::128, rest::binary>>} = Wire.take_varint(spawn)
    {type, _} = Wire.take_varint(rest)
    assert type == EntityTypes.id("minecraft:interaction")

    on = fn relation ->
      run.(
        "execute as @e[type=interaction,distance=..2] on #{relation} run data get entity @s Health"
      )
    end

    assert on.("attacker") == ""
    Client.send_packet(client, :play, "attack", Wire.varint(id))
    Valimc.TestWait.until(fn -> on.("attacker") =~ ctx.name end)
    assert on.("target") == ""

    Client.send_packet(client, :play, "interact", [
      Wire.varint(id),
      Wire.varint(0),
      PackedVelocity.encode({0.0, 1.0, 0.0}),
      <<0>>
    ])

    Valimc.TestWait.until(fn -> on.("target") =~ ctx.name end)
    assert run.("summon block_display ~ ~1 ~ {block_state:\"minecraft:stone\"}") =~ "Block"
    {spawn, _client} = Client.await(client, :play, "add_entity")
    {_, <<_uuid::128, rest::binary>>} = Wire.take_varint(spawn)
    {type, _} = Wire.take_varint(rest)
    assert type == EntityTypes.id("minecraft:block_display")
  end
end
