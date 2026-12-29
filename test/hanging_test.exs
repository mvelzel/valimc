defmodule Valimc.HangingTest do
  @moduledoc """
  Paintings and item frames in an owner (VMC-051c1): placed on a wall,
  saved, used, read by a comparator, hit, shot, blown up, pushed by a piston
  and let go by their wall. Their rules are checked against vanilla by
  `scripts/check_hangings.exs`.
  """
  use ExUnit.Case, async: true
  alias Valimc.Data.Blocks
  alias Valimc.Entity.{Body, Creation, Hanging, Projectile, Store}
  alias Valimc.Protocol.ItemStack
  alias Valimc.TestScope
  alias Valimc.World.{GameEvents, Region}

  setup do
    nonce = System.unique_integer([:positive])
    key = {117_000 + rem(nonce, 333) * 3, 3400}
    base = Path.join(System.tmp_dir!(), "valimc-hanging-#{nonce}")
    east = {elem(key, 0) + 1, 3400}
    scopes = [key, east]
    TestScope.isolate(scopes, world_path: base, item_simulation: true, region_ticks: :manual)

    on_exit(fn ->
      for key <- scopes, {pid, _} <- Valimc.TestWorld.registered(key), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    {:ok, owner} = Valimc.TestWorld.owner(key)
    {rx, rz} = key
    {x0, z0} = {rx * 128 + 40, rz * 128 + 40}

    # A wall five wide and high, its south face hung on.
    wall = for dx <- 0..4, y <- 70..74, into: %{}, do: {{x0 + dx, y, z0}, stone()}
    set(owner, wall)
    :ok = TestScope.simulate(owner, key)
    %{key: key, east: east, owner: owner, x: x0, z: z0 + 1, wall: wall}
  end

  defp stone, do: Blocks.default_state("stone")
  defp air, do: Blocks.default_state("air")

  defp set(owner, edits) do
    {:ok, observed} = Region.observe_blocks(owner, Map.keys(edits))
    {:ok, _} = Region.set_blocks(owner, observed.fence, edits)
  end

  defp hang(owner, item, cell, facing \\ 3) do
    stack = if is_binary(item), do: ItemStack.new(item), else: item
    type = Hanging.of_item(stack)
    Region.hang(owner, %{type: type, cell: cell, facing: facing, stack: stack, operator: false})
  end

  defp store(owner), do: Valimc.TestRegion.section(owner).entities.store

  defp hung(owner),
    do:
      for(
        {_, %{body: %Body{type: type}} = e} <- store(owner).entries,
        Hanging.hanging?(type),
        do: e
      )

  defp dropped(owner) do
    for {_, %{stack: stack}} <- store(owner).entries, do: {stack.item_id, stack.count}
  end

  defp id(name), do: ItemStack.new(name).item_id

  defp punch(owner, entry, attacker \\ %{}) do
    player =
      Map.merge(
        %{creative: false, player: true, type: "minecraft:player", uuid: <<9::128>>},
        attacker
      )

    source = Valimc.Living.DamageSource.new(:player_attack)
    Region.hurt_entity(owner, entry.entity.uuid, %{source: source, amount: 0.0, attacker: player})
  end

  test "a painting takes the largest size that fits and comes back from its log", ctx do
    assert :ok = hang(ctx.owner, "painting", {ctx.x + 1, 71, ctx.z})
    [entry] = hung(ctx.owner)
    assert Hanging.size(entry.body.data.variant) == {4, 4}
    # Its box covers the wall: nothing else fits, but a frame beside it does.
    assert :consumed = hang(ctx.owner, "painting", {ctx.x + 2, 72, ctx.z})
    assert :consumed = hang(ctx.owner, "item_frame", {ctx.x + 2, 72, ctx.z})
    assert :ok = hang(ctx.owner, "glow_item_frame", {ctx.x + 4, 74, ctx.z})

    :ok = Region.flush(elem(ctx.owner, 0))
    before = Enum.sort(for e <- hung(ctx.owner), do: {e.entity.uuid, e.entity.x, e.body})
    TestScope.kill(elem(ctx.owner, 0))
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    assert before == Enum.sort(for e <- hung(owner), do: {e.entity.uuid, e.entity.x, e.body})
  end

  test "a named item and its entity data make the entity", ctx do
    stack = %{
      ItemStack.new("item_frame")
      | components: %{
          "minecraft:custom_name" => {:string, "Sign"},
          "minecraft:entity_data" => %{
            "id" => "minecraft:item_frame",
            "data" => {:compound, %{"Invisible" => {:byte, 1}}}
          }
        }
    }

    assert :ok = hang(ctx.owner, stack, {ctx.x, 70, ctx.z})
    [%{body: body} = entry] = hung(ctx.owner)
    assert body.custom_name == {:string, "Sign"} and body.data.invisible
    assert {:shared_flags, 0x20, 0} in Body.values(body)

    assert {:ok, %ItemStack{components: named}} =
             Region.picked_entity(ctx.owner, entry.entity.uuid)

    assert named == %{"minecraft:custom_name" => {:string, "Sign"}}
  end

  test "a comparator reads a frame through the wall as it is filled, turned and emptied", ctx do
    behind = {ctx.x + 2, 70, ctx.z - 2}
    # South of the wall hangs the frame: the comparator north of it faces south.
    comparator =
      Blocks.state("comparator", %{"facing" => "south", "mode" => "compare", "powered" => "false"})

    set(ctx.owner, %{{ctx.x + 2, 69, ctx.z - 2} => stone()})
    set(ctx.owner, %{behind => comparator})
    assert :ok = hang(ctx.owner, "item_frame", {ctx.x + 2, 70, ctx.z})
    [%{entity: %{uuid: uuid}} = entry] = hung(ctx.owner)

    output = fn ->
      {:ok, _} = Region.step(ctx.owner, 4)
      Map.get(Valimc.TestRegion.section(ctx.owner).comparators, behind, 0)
    end

    assert output.() == 0
    assert {:ok, true} = Region.use_frame(ctx.owner, uuid, ItemStack.new("apple", 3))
    assert output.() == 1
    assert {:ok, false} = Region.use_frame(ctx.owner, uuid, ItemStack.new("apple", 3))
    assert output.() == 2
    assert {:ok, false} = Region.use_frame(ctx.owner, uuid, nil)
    assert output.() == 3

    # The item goes first, then the frame.
    assert {:ok, %{hurt: true}} = punch(ctx.owner, entry)
    assert output.() == 0
    assert dropped(ctx.owner) == [{id("apple"), 1}]
    assert :pass = Region.use_frame(ctx.owner, uuid, nil)
    assert {:ok, %{hurt: true}} = punch(ctx.owner, entry)
    assert hung(ctx.owner) == []
    assert Enum.sort(dropped(ctx.owner)) == Enum.sort([{id("apple"), 1}, {id("item_frame"), 1}])
  end

  test "they fall within 101 ticks of their wall going, and creative takes them whole", ctx do
    assert :ok = hang(ctx.owner, "item_frame", {ctx.x, 70, ctx.z})
    assert :ok = hang(ctx.owner, "painting", {ctx.x + 2, 72, ctx.z})
    {:ok, _} = Region.step(ctx.owner, 102)
    assert length(hung(ctx.owner)) == 2
    set(ctx.owner, Map.new(ctx.wall, fn {cell, _} -> {cell, air()} end))
    assert length(hung(ctx.owner)) == 2
    {:ok, _} = Region.step(ctx.owner, 101)
    assert hung(ctx.owner) == []

    assert Enum.sort(dropped(ctx.owner)) ==
             Enum.sort([{id("painting"), 1}, {id("item_frame"), 1}])

    set(ctx.owner, ctx.wall)
    assert :ok = hang(ctx.owner, "item_frame", {ctx.x, 70, ctx.z})
    [entry] = hung(ctx.owner)
    {:ok, true} = Region.use_frame(ctx.owner, entry.entity.uuid, ItemStack.new("clock"))
    {:ok, _} = punch(ctx.owner, entry, %{creative: true})
    {:ok, _} = punch(ctx.owner, entry, %{creative: true})
    assert hung(ctx.owner) == [] and length(dropped(ctx.owner)) == 2
  end

  test "an arrow, a blast and a piston take them off; a fixed frame stays", ctx do
    fixed = %{
      ItemStack.new("item_frame")
      | components: %{
          "minecraft:entity_data" => %{
            "id" => "minecraft:item_frame",
            "data" => {:compound, %{"Fixed" => {:byte, 1}}}
          }
        }
    }

    assert :ok = hang(ctx.owner, "item_frame", {ctx.x, 71, ctx.z})
    arrow = %{Projectile.new("minecraft:arrow", nil) | velocity: {0.0, 0.0, -2.0}}
    at = {ctx.x + 0.5, 71.6, ctx.z + 3.0}
    :ok = Region.drop_items(ctx.owner, [Store.body_record(arrow, <<7::128>>, at)])
    {:ok, _} = Region.step(ctx.owner, 3)
    assert hung(ctx.owner) == [] and dropped(ctx.owner) == [{id("item_frame"), 1}]

    # A piston pushes a block through the frame's cell from the side.
    set(ctx.owner, %{
      {ctx.x - 2, 70, ctx.z} =>
        Blocks.state("piston", %{"facing" => "east", "extended" => "false"})
    })

    set(ctx.owner, %{{ctx.x - 1, 70, ctx.z} => stone()})
    assert :ok = hang(ctx.owner, "painting", {ctx.x, 70, ctx.z})
    set(ctx.owner, %{{ctx.x - 2, 69, ctx.z} => Blocks.default_state("redstone_block")})
    {:ok, _} = Region.step(ctx.owner, 6)
    assert hung(ctx.owner) == []

    assert :ok = hang(ctx.owner, fixed, {ctx.x + 3, 73, ctx.z})
    assert :ok = hang(ctx.owner, "glow_item_frame", {ctx.x + 4, 73, ctx.z})
    tnt = Store.body_record(Body.primed_tnt(1), <<8::128>>, {ctx.x + 4.0, 73.0, ctx.z + 1.5})
    :ok = Region.drop_items(ctx.owner, [tnt])
    {:ok, _} = Region.step(ctx.owner, 3)
    assert [%{body: %{type: "minecraft:item_frame", data: %{fixed: true}}}] = hung(ctx.owner)
  end

  test "what a creative player's TNT blows off leaves nothing", ctx do
    assert :ok = hang(ctx.owner, "item_frame", {ctx.x + 4, 73, ctx.z})
    by = %{uuid: <<5::128>>, entity_id: 5, player: true, creative: true}
    record = Valimc.World.Explosion.primed_record({ctx.x + 4, 73, ctx.z + 1}, 1, by)
    :ok = Region.drop_items(ctx.owner, [record])
    {:ok, _} = Region.step(ctx.owner, 3)
    assert hung(ctx.owner) == []
    refute List.keymember?(dropped(ctx.owner), id("item_frame"), 0)
  end

  test "who breaks one is told of it", ctx do
    assert :ok = hang(ctx.owner, "item_frame", {ctx.x, 73, ctx.z})
    [entry] = hung(ctx.owner)
    source = Valimc.Living.DamageSource.new(:player_attack)
    player = %{creative: false, player: true, type: "minecraft:player", uuid: <<9::128>>}
    hit = %{source: source, amount: 1.0, attacker: player}
    resolve = &elem(Valimc.World.Section.Hangings.resolve(entry, &1), 0)
    assert {:break, [_], ^player} = resolve.(hit)
    assert {:break, [_]} = resolve.(%{hit | attacker: nil})
  end

  # VMC-051e's game events: what a listener near them hears.
  test "a frame is heard as it is hung, filled, turned, emptied and broken", ctx do
    at = {ctx.x + 1, 72, ctx.z}
    ear = fn fun -> Valimc.TestRegion.within(ctx.owner, fun) end
    ear.(fn -> GameEvents.listen(:ear, {ctx.x + 1.5, 72.5, ctx.z + 0.5}, 32) end)

    heard = fn ->
      {:ok, _} = Region.step(ctx.owner, 2)
      for event <- ear.(fn -> GameEvents.heard(:ear) end), do: event.event
    end

    :ok = hang(ctx.owner, "item_frame", at)
    assert heard.() == [:entity_place]
    [frame] = hung(ctx.owner)
    assert {:ok, true} = Region.use_frame(ctx.owner, frame.entity.uuid, ItemStack.new("clock"))
    assert heard.() == [:block_change]
    punch(ctx.owner, frame)
    assert heard.() == [:block_change]
    punch(ctx.owner, frame)
    assert Enum.sort(heard.()) == [:block_change, :entity_die]

    # A shot is its shooter's doing.
    :ok = hang(ctx.owner, "item_frame", at)
    heard.()
    owner = %{uuid: <<5::128>>, id: 5, player: true}
    arrow = %{Projectile.new("minecraft:arrow", owner) | velocity: {0.0, 0.0, -2.0}}
    place = {ctx.x + 1.5, 72.6, ctx.z + 3.0}
    :ok = Region.drop_items(ctx.owner, [Store.body_record(arrow, <<7::128>>, place)])
    {:ok, _} = Region.step(ctx.owner, 3)
    events = ear.(fn -> GameEvents.heard(:ear) end)
    assert %{source: %{player: <<5::128>>}} = Enum.find(events, &(&1.event == :block_change))

    # One whose wall goes is discarded: a frame changes, and nothing died.
    :ok = hang(ctx.owner, "item_frame", at)
    assert heard.() == [:entity_place]
    set(ctx.owner, Map.new(ctx.wall, fn {cell, _} -> {cell, air()} end))
    {:ok, _} = Region.step(ctx.owner, 101)
    assert hung(ctx.owner) == []
    events = heard.()
    assert :block_change in events and :entity_die not in events
  end

  test "a teleported frame hangs in the cell there, across a group line too", ctx do
    assert :ok = hang(ctx.owner, "item_frame", {ctx.x, 70, ctx.z})
    [%{entity: %{uuid: uuid}, body: %{data: data}}] = hung(ctx.owner)
    {x, z} = {ctx.x + 3, ctx.z}
    :ok = Region.move_entity(ctx.owner, uuid, {x + 0.2, 72.9, z + 0.9}, {90.0, 10.0})
    [%{entity: e, body: body}] = hung(ctx.owner)
    assert body.data == %{data | cell: {x, 72, z}} and {body.yaw, body.pitch} == {0.0, 0.0}
    assert {e.x, e.y, e.z} == {x + 0.5, 72.5, z + 0.03125}

    # Over the group line it is handed off, hung in its new cell.
    {:ok, other} = Valimc.TestWorld.owner(ctx.east)
    :ok = Region.move_entity(ctx.owner, uuid, {x + 100.0, 72.0, z + 0.0}, nil)
    Valimc.TestWait.until(fn -> hung(ctx.owner) == [] and hung(other) != [] end)
    [%{entity: e, body: body}] = hung(other)
    assert body.data == %{data | cell: {x + 100, 72, z}} and e.uuid == uuid
    assert {e.x, e.y, e.z} == {x + 100.5, 72.5, z + 0.03125}
  end

  test "/summon hangs one where it is told", ctx do
    tags = %{"Facing" => {:byte, 3}, "variant" => {:string, "minecraft:kebab"}}
    at = {ctx.x + 1.5, 71.5, ctx.z + 0.5}
    given = Map.delete(tags, "Facing")
    {:ok, [{painting, nil}]} = Creation.summoned("minecraft:painting", given, at)
    assert painting.data.variant == "minecraft:kebab"

    {:ok, [{frame, nil}]} =
      Creation.summoned("minecraft:item_frame", %{"Facing" => {:byte, 3}}, at)

    :ok = Region.drop_items(ctx.owner, [frame])
    [%{body: body}] = hung(ctx.owner)
    assert body.data.cell == {ctx.x + 1, 71, ctx.z} and body.data.facing == 3
    {:ok, _} = Region.step(ctx.owner, 102)
    assert length(hung(ctx.owner)) == 1
  end

  test "/data fills a frame, and hangs a painting where it says", ctx do
    assert :ok = hang(ctx.owner, "item_frame", {ctx.x, 70, ctx.z})
    assert :ok = hang(ctx.owner, "painting", {ctx.x + 2, 71, ctx.z})
    [frame, painting] = Enum.sort_by(hung(ctx.owner), &Hanging.frame?(&1.body.type), :desc)

    load = fn uuid, given ->
      {:ok, %{^uuid => read}} = Region.entity_data(ctx.owner, [uuid])
      Region.put_entity_data(ctx.owner, uuid, read, Map.merge(read, given))
    end

    item = Valimc.Protocol.ItemData.tag(ItemStack.new("clock", 1))
    uuid = frame.entity.uuid
    assert {:ok, nil} = load.(uuid, %{"Item" => item, "ItemRotation" => {:byte, 3}})
    {:ok, %{^uuid => read}} = Region.entity_data(ctx.owner, [uuid])
    assert %{"Item" => ^item, "ItemRotation" => {:byte, 3}, "Facing" => {:byte, 3}} = read

    # `/item` reaches it as slot 0, and nothing else of it.
    clock = ItemStack.new("clock")
    assert {:ok, [^clock]} = Region.slots(ctx.owner, {:entity, uuid}, {:read, [0, 1]})
    put = {:put, [0], [ItemStack.new("map")], :once}
    assert {:ok, {1, 1}} = Region.slots(ctx.owner, {:entity, uuid}, put)

    assert [%{item: %{item_id: item}}] =
             for(f <- hung(ctx.owner), f.body.data[:item], do: f.body.data)

    assert item == id("map")

    # A painting two wide: its middle is on the line between two cells.
    uuid = painting.entity.uuid
    cell = {:int_array, <<ctx.x + 1::signed-32, 72::signed-32, ctx.z::signed-32>>}
    given = %{"block_pos" => cell, "variant" => {:string, "minecraft:pool"}}
    assert {:ok, {_, _, _} = at} = load.(uuid, given)
    :ok = Region.move_entity(ctx.owner, uuid, at, {0.0, 0.0})
    painting = Enum.find(hung(ctx.owner), &(&1.entity.uuid == uuid))
    assert painting.body.data.cell == {ctx.x + 1, 72, ctx.z}
    assert {painting.entity.x, painting.entity.y, painting.entity.z} == at

    assert at == {ctx.x + 1.0, 72.5, ctx.z + 0.03125} or
             at == {ctx.x + 2.0, 72.5, ctx.z + 0.03125}
  end

  test "frames stored before they had data hang with what generation gave them", _ctx do
    record = %{
      kind: :object,
      uuid: <<5::128>>,
      x: 10.5,
      y: 65.5,
      z: -3.5,
      type: "minecraft:item_frame",
      rotation: {90.0, 0.0, 90.0},
      velocity: {0.0, 0.0, 0.0},
      on_ground: false,
      no_gravity: false,
      data: %{},
      preserved: ~s({Facing:4b,Item:{id:"minecraft:elytra",count:1}})
    }

    assert {:ok, %Body{data: data, preserved: nil}} = Body.restore(record)
    assert %{cell: {10, 65, -4}, facing: 4, item: %ItemStack{}} = data
  end

  test "their saves come back as they were, with what ValiMC does not read", ctx do
    assert :ok = hang(ctx.owner, "painting", {ctx.x + 1, 71, ctx.z})
    assert :ok = hang(ctx.owner, "item_frame", {ctx.x + 4, 74, ctx.z})
    frame = Enum.find(hung(ctx.owner), &Hanging.frame?(&1.body.type))
    {:ok, true} = Region.use_frame(ctx.owner, frame.entity.uuid, ItemStack.new("clock"))

    for entry <- hung(ctx.owner) do
      record = Store.record(entry)
      {:compound, fields} = tag = compound(record)
      assert {:live, [^record]} = Valimc.Storage.Anvil.Entity.convert(tag)
      glowing = {:compound, Map.put(fields, "Glowing", {:byte, 1})}
      assert {:live, [kept]} = Valimc.Storage.Anvil.Entity.convert(glowing)
      assert ^glowing = compound(kept)
    end
  end

  # What an export writes of `record`.
  defp compound(record) do
    [{_chunk, tag}] = Valimc.Storage.Anvil.Entity.tags([record])
    tag
  end
end

defmodule Valimc.HangingConnectionTest do
  use ExUnit.Case, async: false
  @moduletag :tcp
  alias Valimc.Data.Blocks
  alias Valimc.Menus.Inventory
  alias Valimc.Protocol.{ItemStack, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.TestPlayer
  alias Valimc.World.Region

  test "a survival player hangs a frame, fills it, picks it, and punches it off" do
    ctx = TestPlayer.scope("Framer", {161_000, 2101}, survival: {2, false})

    player =
      Map.merge(ctx.pose, %{
        game_mode: Valimc.Player.GameMode.new(:survival),
        abilities: Valimc.Player.Abilities.for_mode(:survival),
        living: %Valimc.Living{health: %Valimc.Living.Health{value: 20.0}},
        motion: %Valimc.Player.Motion{},
        food: %Valimc.Player.Food{}
      })

    slots = %{36 => ItemStack.new("item_frame", 2), 37 => ItemStack.new("clock", 2)}
    TestPlayer.save(ctx, player, %Inventory{slots: slots})
    {client, pid} = TestPlayer.login(ctx)
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    {x, y, z} = at = {floor(ctx.pose.x) + 3, floor(ctx.pose.y) + 1, floor(ctx.pose.z)}
    {:ok, seen} = Region.observe_blocks(owner, [at])
    {:ok, _} = Region.set_blocks(owner, seen.fence, %{at => Blocks.default_state("stone")})

    Client.send_packet(client, :play, "use_item_on", [
      Wire.varint(0),
      Wire.position(at),
      Wire.varint(4),
      <<0.0::float-32, 0.5::float-32, 0.5::float-32, 0, 0>>,
      Wire.varint(1)
    ])

    # The spawn may come before the acknowledgement.
    {spawn, client} = Client.await(client, :play, "add_entity")
    Valimc.TestWait.until(fn -> TestPlayer.state(pid).inventory.slots[36].count == 1 end)
    {id, <<_uuid::128, rest::binary>>} = Wire.take_varint(spawn)
    {type, <<sx::float-64, sy::float-64, sz::float-64, _::binary>>} = Wire.take_varint(rest)
    assert type == Valimc.Data.EntityTypes.id("minecraft:item_frame")
    assert {sx, sy, sz} == {x - 1.0, y * 1.0, z * 1.0}

    frame = fn -> Valimc.TestRegion.section(owner).entities.store.entries[id] end
    Client.send_packet(client, :play, "set_carried_item", <<1::16>>)

    Client.send_packet(client, :play, "interact", [
      Wire.varint(id),
      Wire.varint(0),
      Valimc.Protocol.PackedVelocity.encode({0.0, 0.0, 0.0}),
      <<0>>
    ])

    Valimc.TestWait.until(fn -> frame.().body.data.item != nil end)
    assert TestPlayer.state(pid).inventory.slots[37].count == 1
    {_, client} = Client.await(client, :play, "set_entity_data")

    Client.send_packet(client, :play, "attack", Wire.varint(id))
    Valimc.TestWait.until(fn -> frame.().body.data.item == nil end)
    Client.send_packet(client, :play, "attack", Wire.varint(id))
    Valimc.TestWait.until(fn -> frame.() == nil end)
  end
end
