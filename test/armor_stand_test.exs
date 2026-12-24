defmodule Valimc.ArmorStandTest do
  @moduledoc """
  Armour stands in an owner (VMC-051c2): placed, dressed, saved, hit, shot,
  blown up, carried over a group line, generated and dispensed. Their rules
  are checked against vanilla by `scripts/check_armor_stands.exs`.
  """
  use ExUnit.Case, async: true
  alias Valimc.Data.Blocks
  alias Valimc.Entity.{Body, Creation, EntityTag, Projectile, Store}
  alias Valimc.Protocol.ItemStack
  alias Valimc.Storage.Anvil
  alias Valimc.TestScope
  alias Valimc.World.{Containers, GameEvents, Region}

  @stand "minecraft:armor_stand"

  setup do
    nonce = System.unique_integer([:positive])
    key = {118_000 + rem(nonce, 333) * 3, 3400}
    base = Path.join(System.tmp_dir!(), "valimc-stand-#{nonce}")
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
    floor = for dx <- -3..3, dz <- -3..3, into: %{}, do: {{x0 + dx, 69, z0 + dz}, state("stone")}
    set(owner, floor)
    :ok = TestScope.simulate(owner, key)
    %{key: key, east: east, owner: owner, x: x0, z: z0}
  end

  defp state(name), do: Blocks.default_state(name)

  defp set(owner, edits) do
    {:ok, observed} = Region.observe_blocks(owner, Map.keys(edits))
    {:ok, _} = Region.set_blocks(owner, observed.fence, edits)
  end

  defp place(owner, cell, stack \\ ItemStack.new("armor_stand")),
    do: Region.place_stand(owner, %{cell: cell, stack: stack, yaw: 45.0, operator: false})

  defp store(owner), do: Valimc.TestRegion.section(owner).entities.store

  defp stands(owner),
    do: for({_, %{body: %{type: @stand}} = entry} <- store(owner).entries, do: entry)

  # What a stand's record says it wears.
  defp worn(entry) do
    {:ok, body} = Body.restore(Store.record(entry))
    for {slot, %ItemStack{} = stack} <- body.mob.equipment, into: %{}, do: {slot, stack.item_id}
  end

  defp dropped(owner),
    do:
      Enum.sort(
        for {_, %{stack: stack}} <- store(owner).entries, do: {stack.item_id, stack.count}
      )

  defp id(name), do: ItemStack.new(name).item_id

  defp punch(owner, entry, attacker \\ %{}) do
    player = %{
      creative: false,
      player: true,
      type: "minecraft:player",
      entity_id: 9,
      uuid: <<9::128>>
    }

    source = Valimc.Living.DamageSource.new(:player_attack)
    hit = %{source: source, amount: 1.0, attacker: Map.merge(player, attacker)}
    Region.hurt_entity(owner, entry.entity.uuid, hit)
  end

  defp click(owner, entry, stack, height) do
    Region.interact_entity(owner, entry.entity.uuid, %{
      item: stack,
      infinite: false,
      player: <<9::128>>,
      sneaking: false,
      height: height,
      holder: %{id: 1, x: 0.0, y: 0.0, z: 0.0, width: 0.6, height: 1.8}
    })
  end

  defp with_data(tags) do
    data = %{"id" => @stand, "data" => {:compound, tags}}
    %{ItemStack.new("armor_stand") | components: %{"minecraft:entity_data" => data}}
  end

  defp summon(owner, tags, at, uuid) do
    {:ok, [{record, nil}]} = Creation.summoned(@stand, tags, at)
    :ok = Region.drop_items(owner, [%{record | uuid: uuid}])
    Enum.find(stands(owner), &(&1.entity.uuid == uuid))
  end

  defp fill(owner, position, stacks) do
    Valimc.TestRegion.replace_section(owner, fn section ->
      {:ok, entry} = Containers.observe(section.containers, position)
      size = tuple_size(entry.slots)
      slots = List.to_tuple(Enum.take(stacks ++ List.duplicate(nil, size), size))

      {:ok, containers, _} =
        Containers.replace(section.containers, position, entry.revision, slots)

      %{section | containers: containers}
    end)
  end

  # VMC-051e's game events.
  test "a stand is heard as it is put down, hit and broken", ctx do
    ear = fn fun -> Valimc.TestRegion.within(ctx.owner, fun) end
    ear.(fn -> GameEvents.listen(:ear, {ctx.x + 0.5, 70.5, ctx.z + 0.5}, 32) end)

    heard = fn ->
      {:ok, _} = Region.step(ctx.owner, 1)
      for event <- ear.(fn -> GameEvents.heard(:ear) end), do: event.event
    end

    assert :ok = place(ctx.owner, {ctx.x, 70, ctx.z})
    assert heard.() == [:entity_place]
    {:ok, _} = Region.step(ctx.owner, 10)
    [stand] = stands(ctx.owner)
    punch(ctx.owner, stand)
    assert heard.() == [:entity_damage]
    [stand] = stands(ctx.owner)
    punch(ctx.owner, stand)
    assert heard.() == [:entity_die]
  end

  test "one stands where there is room, is dressed by hand and comes back from its log", ctx do
    assert :ok = place(ctx.owner, {ctx.x, 70, ctx.z})
    assert {:error, _} = place(ctx.owner, {ctx.x, 71, ctx.z})
    set(ctx.owner, %{{ctx.x + 2, 71, ctx.z} => state("stone")})
    assert {:error, _} = place(ctx.owner, {ctx.x + 2, 70, ctx.z})
    [entry] = stands(ctx.owner)
    assert entry.body.yaw == 45.0

    assert {:ok, %{hand: {:set, nil}}} =
             click(ctx.owner, entry, ItemStack.new("iron_helmet"), 0.1)

    # A stack is worn one at a time; a block goes on its head only if free.
    boots = ItemStack.new("leather_boots")
    assert {:ok, %{hand: {:set, nil}}} = click(ctx.owner, entry, boots, 0.1)
    [entry] = stands(ctx.owner)
    assert worn(entry) == %{head: id("iron_helmet"), feet: id("leather_boots")}

    # Without arms it holds nothing, and an empty hand takes what it points at.
    refute match?({:ok, %{hand: {:set, _}}}, click(ctx.owner, entry, ItemStack.new("stick"), 1.0))
    assert {:ok, %{hand: {:set, taken}}} = click(ctx.owner, entry, nil, 1.8)
    assert taken.item_id == id("iron_helmet")

    :ok = Region.flush(elem(ctx.owner, 0))
    {:ok, _} = Region.step(ctx.owner, 5)
    [entry] = stands(ctx.owner)
    before = Store.record(entry)
    TestScope.kill(elem(ctx.owner, 0))
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    [entry] = stands(owner)

    assert Map.take(Store.record(entry), [:x, :y, :z, :data]) ==
             Map.take(before, [:x, :y, :z, :data])

    assert worn(entry) == %{feet: id("leather_boots")}
  end

  test "two quick hits break it, a creative one leaves nothing, and it drops what it wears",
       ctx do
    named = %{
      ItemStack.new("armor_stand")
      | components: %{"minecraft:custom_name" => {:string, "Al"}}
    }

    assert :ok = place(ctx.owner, {ctx.x, 70, ctx.z}, named)
    [entry] = stands(ctx.owner)
    {:ok, _} = click(ctx.owner, entry, ItemStack.new("iron_helmet"), 0.1)
    {:ok, _} = Region.step(ctx.owner, 10)
    punch(ctx.owner, entry)
    assert [_] = stands(ctx.owner)
    # Six ticks on, the next hit only shakes it again.
    {:ok, _} = Region.step(ctx.owner, 6)
    punch(ctx.owner, entry)
    assert [_] = stands(ctx.owner)
    punch(ctx.owner, entry)
    assert stands(ctx.owner) == []
    assert dropped(ctx.owner) == Enum.sort([{id("armor_stand"), 1}, {id("iron_helmet"), 1}])

    assert %{stack: %{components: %{"minecraft:custom_name" => {:string, "Al"}}}} =
             Enum.find_value(store(ctx.owner).entries, fn {_, e} ->
               if e.stack.item_id == id("armor_stand"), do: e
             end)

    assert :ok = place(ctx.owner, {ctx.x + 2, 70, ctx.z})
    [entry] = stands(ctx.owner)
    punch(ctx.owner, entry, %{creative: true})
    assert stands(ctx.owner) == [] and length(dropped(ctx.owner)) == 2
  end

  test "an arrow breaks it, a blast takes it, a marker and lightning's bolt pass it", ctx do
    assert :ok = place(ctx.owner, {ctx.x, 70, ctx.z})

    shoot = fn uuid, at ->
      arrow = %{Projectile.new("minecraft:arrow", nil) | velocity: {0.0, 0.0, -2.0}}
      :ok = Region.drop_items(ctx.owner, [Store.body_record(arrow, uuid, at)])
      {:ok, _} = Region.step(ctx.owner, 3)
    end

    shoot.(<<1::128>>, {ctx.x + 0.5, 71.0, ctx.z + 3.0})
    assert stands(ctx.owner) == []
    assert {id("armor_stand"), 1} in dropped(ctx.owner)

    marker = %{"Marker" => {:byte, 1}, "NoGravity" => {:byte, 1}}
    assert summon(ctx.owner, marker, {ctx.x + 0.5, 70.0, ctx.z + 0.5}, <<2::128>>)
    shoot.(<<3::128>>, {ctx.x + 0.5, 70.0, ctx.z + 3.0})
    assert [%{entity: %{uuid: <<2::128>>}}] = stands(ctx.owner)

    assert summon(ctx.owner, %{}, {ctx.x + 2.5, 70.0, ctx.z + 0.5}, <<4::128>>)
    tnt = Store.body_record(Body.primed_tnt(1), <<8::128>>, {ctx.x + 2.5, 70.0, ctx.z + 2.0})
    :ok = Region.drop_items(ctx.owner, [tnt])
    {:ok, _} = Region.step(ctx.owner, 3)
    assert [%{entity: %{uuid: <<2::128>>}}] = stands(ctx.owner)
  end

  # VMC-097d, `AbstractThrownPotion.affectEntitiesAround`.
  test "a splash of water puts a burning one out, within four blocks", ctx do
    fire = %{"Fire" => {:short, 200}, "NoGravity" => {:byte, 1}}
    summon(ctx.owner, fire, {ctx.x + 1.5, 70.0, ctx.z + 0.5}, <<1::128>>)
    summon(ctx.owner, fire, {ctx.x + 5.5, 70.0, ctx.z + 0.5}, <<2::128>>)
    water = Valimc.Data.PotionTypes.id("water")
    contents = %{Valimc.Protocol.PotionContents.empty() | potion: water}
    components = %{"minecraft:potion_contents" => contents}
    stack = %{ItemStack.new("splash_potion") | components: components}
    bottle = %{Projectile.new("minecraft:splash_potion", nil, stack) | velocity: {0.0, -0.5, 0.0}}
    at = {ctx.x + 0.5, 70.3, ctx.z + 0.5}
    :ok = Region.drop_items(ctx.owner, [Store.body_record(bottle, <<3::128>>, at)])
    {:ok, _} = Region.step(ctx.owner, 3)

    burning =
      for entry <- stands(ctx.owner), into: %{} do
        {:compound, fields} = compound(Store.record(entry))
        {:short, fire} = fields["Fire"]
        {entry.entity.uuid, fire > 0}
      end

    assert burning == %{<<1::128>> => false, <<2::128>> => true}
  end

  test "/summon poses it, and it falls, unless it has no gravity", ctx do
    pose =
      {:compound,
       %{"Head" => {:list, {:float, for(n <- [10.0, 20.0, 370.0], do: <<n::float-32>>)}}}}

    tags = %{"Pose" => pose, "Small" => {:byte, 1}, "ShowArms" => {:byte, 1}}
    entry = summon(ctx.owner, tags, {ctx.x + 0.5, 72.0, ctx.z + 0.5}, <<1::128>>)
    assert %{head: {10.0, 20.0, 10.0}, small: true, show_arms: true} = entry.body.data
    fixed = Map.put(tags, "NoGravity", {:byte, 1})
    assert summon(ctx.owner, fixed, {ctx.x + 2.5, 72.0, ctx.z + 0.5}, <<2::128>>)
    {:ok, _} = Region.step(ctx.owner, 40)
    heights = Map.new(stands(ctx.owner), &{&1.entity.uuid, &1.entity.y})
    assert heights == %{<<1::128>> => 70.0, <<2::128>> => 72.0}
  end

  # VMC-097e: it takes no turns while nothing around it changes.
  test "one at rest wakes as its floor goes, as fire or water comes and beside a mob", ctx do
    {x, z} = {ctx.x, ctx.z}
    for dx <- [-3, -1, 1, 3], do: :ok = place(ctx.owner, {x + dx, 70, z})
    {:ok, _} = Region.step(ctx.owner, 40)
    at = fn dx -> Enum.find(stands(ctx.owner), &(floor(&1.entity.x) == x + dx)) end

    # A mob near takes the resting ones into its tick.
    {:ok, cow} = Body.new("minecraft:cow")
    cow = put_in(cow.mob.no_ai, true)
    record = Store.body_record(cow, <<7::128>>, {x + 0.5, 70.0, z + 2.5})
    :ok = Region.drop_items(ctx.owner, [record])
    {:ok, _} = Region.step(ctx.owner, 20)
    assert Enum.all?(stands(ctx.owner), &(&1.entity.y == 70.0))

    set(ctx.owner, %{{x - 3, 69, z} => state("air"), {x - 3, 65, z} => state("stone")})
    set(ctx.owner, %{{x - 1, 70, z} => state("lava")})
    {:ok, _} = Region.step(ctx.owner, 40)
    assert at.(-3).entity.y == 66.0
    assert at.(-1) == nil or Valimc.TestBodies.body(at.(-1)).mob.living.fire_ticks > 0
    assert at.(1).entity.y == 70.0

    # A hit finds it at rest too.
    punch(ctx.owner, at.(3))
    {:ok, _} = Region.step(ctx.owner, 1)
    punch(ctx.owner, at.(3))
    {:ok, _} = Region.step(ctx.owner, 1)
    assert at.(3) == nil
  end

  test "/data poses, shrinks and dresses it", ctx do
    entry = summon(ctx.owner, %{}, {ctx.x + 0.5, 70.0, ctx.z + 0.5}, <<1::128>>)
    uuid = entry.entity.uuid
    {:ok, %{^uuid => read}} = Region.entity_data(ctx.owner, [uuid])
    assert %{"Pose" => {:compound, none}, "Small" => {:byte, 0}} = read
    assert none == %{}
    head = Valimc.Data.NBT.list(for n <- [0.0, 45.0, 0.0], do: Valimc.Data.NBT.float(n))
    helmet = Valimc.Protocol.ItemData.tag(ItemStack.new("iron_helmet"))

    given = %{
      "Pose" => {:compound, %{"Head" => head}},
      "Small" => {:byte, 1},
      "equipment" => {:compound, %{"head" => helmet}}
    }

    {:ok, nil} = Region.put_entity_data(ctx.owner, uuid, read, Map.merge(read, given))
    [entry] = stands(ctx.owner)
    assert %{small: true, head: {+0.0, 45.0, +0.0}} = entry.body.data
    assert {_, height, _} = Body.dimensions(entry.body)
    assert_in_delta height, 0.9875, 1.0e-6
    {:ok, %{^uuid => read}} = Region.entity_data(ctx.owner, [uuid])
    assert given == Map.take(read, Map.keys(given))
  end

  test "it keeps its clothes and pose over a group line", ctx do
    helmet = Valimc.Protocol.ItemData.tag(ItemStack.new("iron_helmet"))
    tags = %{"equipment" => {:compound, %{"head" => helmet}}, "ShowArms" => {:byte, 1}}
    entry = summon(ctx.owner, tags, {ctx.x + 0.5, 70.0, ctx.z + 0.5}, <<1::128>>)
    {:ok, other} = Valimc.TestWorld.owner(ctx.east)

    :ok =
      Region.move_entity(ctx.owner, entry.entity.uuid, {ctx.x + 100.0, 72.0, ctx.z + 0.5}, nil)

    Valimc.TestWait.until(fn -> stands(ctx.owner) == [] and stands(other) != [] end)
    [moved] = stands(other)
    assert moved.body.data == entry.body.data and worn(moved) == %{head: id("iron_helmet")}
  end

  test "a generated one wears and poses as its template says, stored before too", ctx do
    {:ok, full} = File.read("priv/worldgen/structure_templates.json")

    [nbt | _] =
      Regex.run(~r/"(\{(?:[^"\\]|\\.)*armor_stand\\"\})"/, full, capture: :all_but_first)

    nbt = JSON.decode!(~s("#{nbt}"))
    {:ok, body} = Body.generated(@stand, nbt, false)
    assert body.preserved == nil and body.mob.equipment[:head].item_id == id("iron_helmet")
    assert {head, _, _} = body.data.head
    assert_in_delta head, 3.978817, 1.0e-5

    at = {ctx.x + 0.5, 70.0, ctx.z + 0.5}
    record = Store.body_record(body, <<1::128>>, at)
    bare = %{record | data: %{}, mob: %{record.mob | equipment: %{}}}
    assert Body.current(Map.put(bare, :preserved, nbt)) == record
    assert Body.current(record) == record
  end

  test "their saves come back as they were, with what ValiMC does not read", ctx do
    tags = %{
      "Pose" => {:compound, %{}},
      "DisabledSlots" => {:int, 5},
      "Invulnerable" => {:byte, 1}
    }

    entry = summon(ctx.owner, tags, {ctx.x + 0.5, 70.0, ctx.z + 0.5}, <<1::128>>)
    record = Store.record(entry)
    {:compound, fields} = tag = compound(record)
    assert fields["DisabledSlots"] == {:int, 5} and fields["Invulnerable"] == {:byte, 1}
    assert {:live, [back]} = Anvil.Entity.convert(tag)
    {:ok, was} = Body.restore(record)
    {:ok, now} = Body.restore(back)
    assert EntityTag.write(now) == EntityTag.write(was)
    glowing = {:compound, Map.put(fields, "Glowing", {:byte, 1})}
    assert {:live, [kept]} = Anvil.Entity.convert(glowing)
    assert ^glowing = compound(kept)
    riding = {:compound, Map.put(fields, "Passengers", {:list, {:compound, [%{}]}})}
    assert Anvil.Entity.convert(riding) == :preserve
  end

  test "a dispenser puts one in front of it with its data", ctx do
    at = {ctx.x - 3, 70, ctx.z}

    set(ctx.owner, %{
      at => Blocks.state("dispenser", %{"facing" => "east", "triggered" => "false"})
    })

    stack = with_data(%{"Small" => {:byte, 1}})
    fill(ctx.owner, at, [stack])
    set(ctx.owner, %{{ctx.x - 3, 71, ctx.z} => state("redstone_block")})
    {:ok, _} = Region.step(ctx.owner, 8)
    assert [%{entity: entity, body: body}] = stands(ctx.owner)
    assert {entity.x, entity.y, entity.z} == {ctx.x - 1.5, 70.0, ctx.z + 0.5}
    assert body.yaw == 270.0
  end

  # What an export writes of `record`.
  defp compound(record) do
    [{_chunk, tag}] = Valimc.Storage.Anvil.Entity.tags([record])
    tag
  end
end

defmodule Valimc.ArmorStandConnectionTest do
  use ExUnit.Case, async: false
  @moduletag :tcp
  alias Valimc.Data.Blocks
  alias Valimc.Menus.Inventory
  alias Valimc.Protocol.{ItemStack, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.TestPlayer
  alias Valimc.World.Region

  test "a survival player places a stand, puts boots on it, takes them back and breaks it" do
    ctx = TestPlayer.scope("Stander", {161_006, 2101}, survival: {2, false})

    player =
      Map.merge(ctx.pose, %{
        game_mode: Valimc.Player.GameMode.new(:survival),
        abilities: Valimc.Player.Abilities.for_mode(:survival),
        living: %Valimc.Living{health: %Valimc.Living.Health{value: 20.0}},
        motion: %Valimc.Player.Motion{},
        food: %Valimc.Player.Food{}
      })

    slots = %{36 => ItemStack.new("armor_stand", 2), 37 => ItemStack.new("golden_boots")}
    TestPlayer.save(ctx, player, %Inventory{slots: slots})
    {client, pid} = TestPlayer.login(ctx)
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    {x, y, z} = at = {floor(ctx.pose.x) + 2, floor(ctx.pose.y) - 1, floor(ctx.pose.z)}
    {:ok, seen} = Region.observe_blocks(owner, [at])
    {:ok, _} = Region.set_blocks(owner, seen.fence, %{at => Blocks.default_state("stone")})

    Client.send_packet(client, :play, "use_item_on", [
      Wire.varint(0),
      Wire.position(at),
      Wire.varint(1),
      <<0.5::float-32, 1.0::float-32, 0.5::float-32, 0, 0>>,
      Wire.varint(1)
    ])

    # Placed first, then sent: a failure tells which of the two did not happen.
    Valimc.TestWait.until(fn -> TestPlayer.state(pid).inventory.slots[36].count == 1 end)
    {spawn, client} = Client.await(client, :play, "add_entity")
    {id, <<_uuid::128, rest::binary>>} = Wire.take_varint(spawn)
    {type, <<sx::float-64, sy::float-64, sz::float-64, _::binary>>} = Wire.take_varint(rest)
    assert type == Valimc.Data.EntityTypes.id("minecraft:armor_stand")
    assert {sx, sy, sz} == {x + 0.5, y + 1.0, z + 0.5}

    click = fn height ->
      Client.send_packet(client, :play, "interact", [
        Wire.varint(id),
        Wire.varint(0),
        Valimc.Protocol.PackedVelocity.encode({0.0, height, 0.0}),
        <<0>>
      ])
    end

    boots = fn -> TestPlayer.state(pid).inventory.slots[37] end
    Client.send_packet(client, :play, "set_carried_item", <<1::16>>)
    click.(1.0)
    Valimc.TestWait.until(fn -> boots.() == nil end)
    {_, client} = Client.await(client, :play, "set_equipment")
    click.(0.2)
    Valimc.TestWait.until(fn -> boots.() == ItemStack.new("golden_boots") end)

    stand = fn -> Valimc.TestRegion.section(owner).entities.store.entries[id] end
    Client.send_packet(client, :play, "attack", Wire.varint(id))
    {_, client} = Client.await(client, :play, "entity_event")
    Client.send_packet(client, :play, "attack", Wire.varint(id))
    Valimc.TestWait.until(fn -> stand.() == nil end)
    {_, _client} = Client.await(client, :play, "remove_entities")
  end
end
