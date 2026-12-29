defmodule Valimc.MobRiderConnectionTest do
  @moduledoc """
  A player on a horse over the wire (VMC-046c2): it gets on a saddled one,
  drives it over a section border, is put back when it moves too far, falls
  and jumps with it, gets off beside it and takes it out of the game and
  back; a wild one throws its rider off or is tamed by it, with the horse's
  effects shown to who rides it. A pig and a strider go by the stick their
  rider holds (VMC-046d1); a camel takes two, sits and dashes (VMC-046d2);
  a nautilus gives its rider breath (VMC-046d3); a happy ghast takes four and
  holds still under who stands on it (VMC-046d4). A mob's charge throws a
  rider off (VMC-046f3). An explosion pushes the mount through its driver's client.
  """
  use ExUnit.Case, async: false
  @moduletag :tcp
  @moduletag timeout: 180_000
  alias Valimc.Entity.{Body, EntityTag, NativeBody, Store}
  alias Valimc.Player.Advancements.Progress
  alias Valimc.Player.Statistics
  alias Valimc.Protocol.{ItemStack, ItemTypes, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.{TestConn, TestPlayer, TestScope, TestWait, TestWorld}
  alias Valimc.World.Region

  @horse <<46::128>>
  # `ServerboundPlayerCommandPacket.Action.START_RIDING_JUMP`
  @jump 3

  setup do
    ctx = TestPlayer.scope("Rider", {52_000, 960}, cleanup_radius: 2, survival: {2, false})
    {rx, rz} = ctx.key
    TestScope.isolate(TestScope.neighborhood(ctx.key, 2), item_simulation: true)

    pose =
      Map.merge(ctx.pose, %{
        x: rx * 128 + 124.5,
        z: rz * 128 + 40.5,
        game_mode: Valimc.Player.GameMode.new(:survival),
        abilities: Valimc.Player.Abilities.for_mode(:survival)
      })

    TestPlayer.save(ctx, pose, Valimc.Menus.Inventory.new())
    ctx = Map.merge(ctx, %{pose: pose, east: {rx + 1, rz}})

    TestWait.until(fn ->
      owners = for x <- rx..(rx + 1), z <- (rz - 1)..rz, do: TestWorld.owner({x, z})
      match?([_], Enum.uniq(for {:ok, {pid, _}} <- owners, do: pid))
    end)

    ctx
  end

  defp horse(ctx, type, at, data) do
    {:ok, body} = Body.new(type)
    {patch, left} = EntityTag.read(type, data)
    true = left == %{}
    {:ok, owner} = TestWorld.owner(ctx.key)
    record = Store.body_record(EntityTag.apply(body, patch), @horse, at)
    :ok = Region.drop_items(owner, [record])
    TestWait.until(fn -> entry(ctx.key) end).entity.entity_id
  end

  defp saddle,
    do:
      {:compound,
       %{"saddle" => {:compound, %{"id" => {:string, "minecraft:saddle"}, "count" => {:int, 1}}}}}

  defp entry(key) do
    with {:ok, {pid, _}} <- TestWorld.existing_owner(key),
         %{sections: %{^key => %{resource: %{entities: %{store: store}}}}} <- :sys.get_state(pid),
         {:ok, {_, id, _}} <- Store.find(store, @horse) do
      store.entries[id]
    else
      _ -> nil
    end
  catch
    :exit, _ -> nil
  end

  defp player(pid), do: TestConn.state(pid).player

  defp drive(client, {x, y, z}, ground \\ 1) do
    move = <<x::float-64, y::float-64, z::float-64, -90.0::float-32, 20.0::float-32, ground>>

    client
    |> Client.send_packet(:play, "move_vehicle", move)
    |> Client.send_packet(:play, "client_tick_end", <<>>)
  end

  defp mount(client, pid, id) do
    client |> interact(id) |> seated(pid)
  end

  defp interact(client, id),
    do: Client.send_packet(client, :play, "interact", [Wire.varint(id), Wire.varint(0), <<0, 0>>])

  defp seated(client, pid) do
    TestWait.until(fn -> player(pid)[:vehicle] end)
    client = Client.barrier(client)
    TestWait.until(fn -> not TestConn.state(pid).teleport_pending end)
    client
  end

  # A session counts how far it rode tick by tick, up to where it last saw
  # its mount.
  defp rode(pid, statistic, range) do
    TestWait.until(fn ->
      TestPlayer.tick(pid)
      Statistics.get(TestConn.state(pid), statistic) in range
    end)
  end

  test "a saddled horse goes where its rider says, jumps, and leaves the game with it", ctx do
    {client, pid} = TestPlayer.login(ctx)
    {hx, hz} = {ctx.pose.x + 2.0, ctx.pose.z}

    id =
      horse(ctx, "minecraft:horse", {hx, 64.0, hz}, %{
        "Tame" => {:byte, 1},
        "equipment" => saddle()
      })

    client = mount(client, pid, id)
    me = player(pid).entity_id
    assert %{type: "minecraft:horse", passengers: [^me]} = player(pid).vehicle
    assert_in_delta player(pid).y, 64.0 + 1.44375 - 0.6, 1.0e-4
    assert [{_, ^me, :player}] = entry(ctx.key).body.players

    # Over the border, a third of a block a tick, looking there and half as
    # far down as its rider.
    look = <<-90.0::float-32, 20.0::float-32, 0>>
    Client.send_packet(client, :play, "move_player_rot", look)
    TestWait.until(fn -> player(pid).yaw == -90.0 end)

    client =
      Enum.reduce(1..12, client, fn i, client ->
        Process.sleep(20)
        drive(client, {hx + i * 0.3, 64.0, hz})
      end)

    TestWait.until(fn -> match?(%{entity: %{x: x}} when x == hx + 12 * 0.3, entry(ctx.east)) end)
    assert entry(ctx.key) == nil
    assert %{body: %{yaw: -90.0, players: [{_, ^me, :player}]}} = entry(ctx.east)
    TestWait.until(fn -> player(pid).vehicle.key == ctx.east end)
    TestWait.until(fn -> abs(entry(ctx.east).body.pitch - 10.0) < 1.0e-6 end)
    rode(pid, :horse_one_cm, 340..365)

    # Fifteen blocks in a tick: back to where it is.
    drive(client, {hx + 20.0, 64.0, hz})
    {back, client} = Client.await(client, :play, "move_vehicle")
    assert <<x::float-64, 64.0::float-64, ^hz::float-64, _::binary>> = back
    assert x == hx + 12 * 0.3

    # It rears as its rider makes it jump, and both take the fall.
    jump = [Wire.varint(me), Wire.varint(@jump), Wire.varint(80)]
    Client.send_packet(client, :play, "player_command", jump)
    TestWait.until(fn -> entry(ctx.east).body.data.standing end)
    client = drive(client, {x, 72.9, hz}, 0)
    Process.sleep(60)
    client = Enum.reduce([70.0, 67.0], client, fn y, c -> drive(c, {x, y, hz}, 0) end)
    client = drive(client, {x, 64.0, hz}, 1)
    TestWait.until(fn -> player(pid).living.health.value < 20.0 end)

    # It leaves the world with its player and comes back with it.
    Client.close(client)
    TestWait.until(fn -> Registry.lookup(Valimc.PlayerRegistry, ctx.uuid) == [] end)
    assert entry(ctx.east) == nil
    {client, pid} = TestPlayer.login(ctx)
    TestPlayer.tick(pid)
    TestWait.until(fn -> player(pid)[:vehicle] end)
    assert %{body: %{data: %{tame: true}, players: [_]}} = entry(ctx.east)
    client = Client.barrier(client)
    TestWait.until(fn -> not TestConn.state(pid).teleport_pending end)

    # Sneaking gets it off on its right hand's side: the horse looks east.
    Client.send_packet(client, :play, "player_input", <<32>>)
    TestWait.until(fn -> player(pid).vehicle == nil end)
    assert entry(ctx.east).body.players == []
    off = player(pid)
    assert_in_delta off.x, x, 1.0e-4
    assert_in_delta off.z, hz + (1.396484375 + 0.6) / 2, 1.0e-4
    assert off.y == 64.0
  end

  # The sounds sent before the answer to a ping, as holder ids.
  defp heard(client, ids \\ []) do
    {id, body, client} = Client.read(client)
    name = Valimc.Protocol.Data.name(:play, :clientbound, id)
    client = Client.auto_reply(client, :play, name, body)

    case name do
      "pong_response" -> {ids, client}
      "sound" -> heard(client, [body |> Wire.take_varint() |> elem(0) | ids])
      _ -> heard(client, ids)
    end
  end

  # `AbstractHorse.tickRidden` (26.4.1): a horse gallops from its sixth step on
  # while its rider rides it forward, and starts over once they do not.
  test "a horse gallops only while its rider rides it forward", ctx do
    {client, pid} = TestPlayer.login(ctx)
    {hx, hz} = {ctx.pose.x - 6.0, ctx.pose.z}
    tame = %{"Tame" => {:byte, 1}, "equipment" => saddle()}
    client = mount(client, pid, horse(ctx, "minecraft:horse", {hx, 64.0, hz}, tame))

    gallop =
      Valimc.Data.BuiltinRegistries.id("minecraft:sound_event", "minecraft:entity.horse.gallop")

    galloped? = fn client, input ->
      Client.send_packet(client, :play, "player_input", <<input>>)

      for i <- Enum.concat(1..16, 15..0//-1), n <- 0..1 do
        Process.sleep(10)
        drive(client, {hx + (i - n / 2) * 0.5, 64.0, hz})
      end

      Process.sleep(150)
      {ids, client} = heard(Client.send_packet(client, :play, "ping_request", <<9::64>>))
      {(gallop + 1) in ids, length(ids), client}
    end

    assert {false, steps, client} = galloped?.(client, 0)
    assert steps > 6
    assert {true, _, client} = galloped?.(client, 1)
    Client.close(client)
  end

  test "a wild horse throws its rider off, and is tamed by its temper", ctx do
    {client, pid} = TestPlayer.login(ctx)
    at = {ctx.pose.x - 4.0, 64.0, ctx.pose.z}
    speed = {:compound, %{"id" => {:string, "minecraft:speed"}, "duration" => {:int, 9999}}}
    effects = Valimc.Data.NBT.list([speed])
    id = horse(ctx, "minecraft:donkey", at, %{"active_effects" => effects})
    {effect, client} = client |> interact(id) |> Client.await(:play, "update_mob_effect")
    assert {^id, _} = Wire.take_varint(effect)
    client = seated(client, pid)

    # A temper of 0 never tames; it betters by five as it throws.
    TestWait.until(fn -> player(pid).vehicle == nil end, 60_000)
    assert %{body: %{data: %{tame: false, temper: 5}, players: []}} = entry(ctx.key)
    {gone, client} = Client.await(client, :play, "remove_mob_effect")
    assert {^id, _} = Wire.take_varint(gone)
    Client.close(client)
  end

  test "a horse at the end of its temper is tamed by its rider", ctx do
    {client, pid} = TestPlayer.login(ctx)
    at = {ctx.pose.x - 4.0, 64.0, ctx.pose.z}
    id = horse(ctx, "minecraft:mule", at, %{"Temper" => {:int, 100}})
    client = mount(client, pid, id)
    TestWait.until(fn -> entry(ctx.key).body.data.tame end, 60_000)
    assert entry(ctx.key).body.data.owner == ctx.uuid
    assert player(pid).vehicle.uuid == @horse

    # Dead, it leaves its rider where it sat, or 0.15 higher if the blow made it rear.
    source = Valimc.Living.DamageSource.new(:generic_kill)
    {:ok, owner} = TestWorld.existing_owner(ctx.key)
    {:ok, _} = Region.hurt_entity(owner, @horse, %{source: source, amount: 500.0, attacker: nil})

    %{y: sat} = player(pid)
    TestWait.until(fn -> player(pid).vehicle == nil end)
    assert sat > 64.5
    assert_in_delta player(pid).y, sat, 0.151
    Client.close(client)
  end

  defp worn(item, damage),
    do: %{ItemStack.new(item) | components: %{"minecraft:damage" => damage}}

  defp select(client, pid, slot) do
    Client.send_packet(client, :play, "set_carried_item", <<slot::16>>)
    TestWait.until(fn -> TestConn.state(pid).inventory.selected == slot end)
  end

  defp use_stick(client),
    do: Client.send_packet(client, :play, "use_item", <<0, 1, 0::float-32, 0::float-32>>)

  # The session says at its tick what it holds; the mob's next turn goes by it.
  defp steered(key, pid, by) do
    TestPlayer.tick(pid)
    TestWait.until(fn -> Body.driven?(entry(key).body) == by end)
  end

  defp hand(pid, slot), do: TestConn.state(pid).inventory.slots[36 + slot]

  test "a pig is saddled, steered by a carrot on a stick and spurred on", ctx do
    slots = %{
      36 => ItemStack.new("saddle"),
      37 => worn("carrot_on_a_stick", 11),
      38 => ItemStack.new("carrot", 8)
    }

    TestPlayer.save(ctx, ctx.pose, %Valimc.Menus.Inventory{slots: slots})
    {client, pid} = TestPlayer.login(ctx)
    {px, pz} = {ctx.pose.x + 2.0, ctx.pose.z}
    id = horse(ctx, "minecraft:pig", {px, 64.0, pz}, %{})
    interact(client, id)
    TestWait.until(fn -> is_map(NativeBody.equipment(entry(ctx.key).body)[:saddle]) end)
    assert hand(pid, 0) == nil

    # Its food is eaten, with a saddle on it too.
    select(client, pid, 2)
    interact(client, id)
    TestWait.until(fn -> entry(ctx.key).body.data.in_love > 0 end)
    assert hand(pid, 2).count == 7
    assert player(pid)[:vehicle] == nil

    # Whoever holds something else only sits on it.
    select(client, pid, 3)
    client = mount(client, pid, id)
    steered(ctx.key, pid, false)
    use_stick(client)
    select(client, pid, 1)
    steered(ctx.key, pid, true)

    # Spurred on, once until that is over.
    %{entity: %{x: x, z: z}} = entry(ctx.key)
    use_stick(client)
    TestWait.until(fn -> hand(pid, 1).components["minecraft:damage"] == 18 end)
    assert entry(ctx.key).body.data.boost_time in 140..980
    use_stick(client)
    client = Client.barrier(client)
    assert hand(pid, 1).components["minecraft:damage"] == 18

    # Over the border by its rider's steps.
    client =
      Enum.reduce(1..16, client, fn i, client ->
        Process.sleep(20)
        drive(client, {x + i * 0.2, 64.0, z})
      end)

    TestWait.until(fn -> match?(%{entity: %{x: ex}} when ex == x + 16 * 0.2, entry(ctx.east)) end)
    TestWait.until(fn -> player(pid).vehicle.key == ctx.east end)
    assert Body.driven?(entry(ctx.east).body)
    rode(pid, :pig_one_cm, 300..340)

    Client.send_packet(client, :play, "player_input", <<32>>)
    TestWait.until(fn -> player(pid).vehicle == nil end)
    assert player(pid).y == 64.0
    Client.close(client)
  end

  # `ConversionType.SINGLE` (VMC-046f2): the player stays on what the pig
  # became.
  test "a struck pig's rider rides the zombified piglin", ctx do
    {client, pid} = TestPlayer.login(ctx)
    at = {ctx.pose.x + 2.0, 64.0, ctx.pose.z}
    id = horse(ctx, "minecraft:pig", at, %{"equipment" => saddle()})
    client = mount(client, pid, id)
    {:ok, owner} = TestWorld.owner(ctx.key)
    :ok = Region.drop_items(owner, [Valimc.World.Lightning.record(at)])

    TestWait.until(fn ->
      match?(%{type: "minecraft:zombified_piglin"}, player(pid)[:vehicle])
    end)

    assert player(pid).vehicle.uuid != @horse
    assert entry(ctx.key) == nil
    Client.close(client)
  end

  test "who rides a mooshroom rides the cow it is sheared to (VMC-060a)", ctx do
    {:ok, owner} = TestWorld.owner(ctx.key)
    at = {ctx.pose.x + 2.0, 64.0, ctx.pose.z}
    {:ok, zombie} = Body.new("minecraft:zombie")
    {:ok, mooshroom} = Body.new("minecraft:mooshroom")
    zombie = %{zombie | mob: %{zombie.mob | vehicle: @horse}}
    rider = <<48::128>>

    records =
      for {body, uuid} <- [{mooshroom, @horse}, {zombie, rider}],
          do: Store.body_record(body, uuid, at)

    :ok = Region.drop_items(owner, records)
    TestWait.until(fn -> entry(ctx.key) end)
    request = %{item: ItemStack.new("shears"), infinite: false, player: <<9::128>>}
    assert {:ok, _} = Region.interact_entity(owner, @horse, request)

    TestWait.until(fn ->
      entries = Map.values(Valimc.TestRegion.section(owner).entities.store.entries)
      cow = Enum.find(entries, &match?(%{body: %{type: "minecraft:cow"}}, &1))
      zombie = Enum.find(entries, &(&1.entity.uuid == rider))
      cow != nil and Store.record(zombie).mob.vehicle == cow.entity.uuid
    end)
  end

  test "a zombie on its horse charges a rider off a pig with its spear", ctx do
    {client, pid} = TestPlayer.login(ctx)
    {x, z} = {ctx.pose.x - 2.0, ctx.pose.z}
    id = horse(ctx, "minecraft:pig", {x, 64.0, z}, %{"equipment" => saddle()})
    client = mount(client, pid, id)
    health = player(pid).living.health.value

    {:ok, owner} = TestWorld.owner(ctx.key)
    steed = <<47::128>>
    {:ok, body} = Body.new("minecraft:zombie_horse")
    {:ok, zombie} = Body.new("minecraft:zombie")

    worn = %{
      mainhand: ItemStack.new("minecraft:iron_spear"),
      head: ItemStack.new("minecraft:leather_helmet")
    }

    zombie = %{zombie | mob: %{zombie.mob | vehicle: steed, equipment: worn}}

    # In the order that links them; the horse stands well off, to gather way.
    records =
      for {body, uuid} <- [{body, steed}, {zombie, <<48::128>>}],
          do: Store.body_record(body, uuid, {x - 14.0, 64.0, z})

    :ok = Region.drop_items(owner, records)
    TestWait.until(fn -> player(pid)[:vehicle] == nil end, 20_000)
    assert Body.alive?(entry(ctx.key).body)
    TestWait.until(fn -> player(pid).living.health.value < health end)
    Client.close(client)
  end

  test "a strider goes by a warped fungus on a stick, which its rider is known for", ctx do
    slots = %{36 => worn("warped_fungus_on_a_stick", 99)}
    TestPlayer.save(ctx, ctx.pose, %Valimc.Menus.Inventory{slots: slots})
    {client, pid} = TestPlayer.login(ctx)
    at = {ctx.pose.x + 2.0, 64.0, ctx.pose.z}
    id = horse(ctx, "minecraft:strider", at, %{"equipment" => saddle()})
    client = mount(client, pid, id)
    steered(ctx.key, pid, true)
    use_stick(client)
    # Worn out, the stick is a fishing rod, which steers nothing.
    TestWait.until(fn -> hand(pid, 0).item_id == ItemTypes.id("fishing_rod") end)
    refute is_map_key(hand(pid, 0).components, "minecraft:damage")
    steered(ctx.key, pid, false)
    assert player(pid).vehicle.uuid == @horse
    done = &Progress.done?(TestConn.state(pid).advancements, &1)
    TestWait.until(fn -> done.("minecraft:nether/ride_strider") end)
    Client.close(client)
  end

  # Another player at the same place.
  test "an explosion's push of a mount goes to the client that steers it", ctx do
    {client, pid} = TestPlayer.login(ctx)
    {client2, pid2} = TestPlayer.login(second(ctx))
    {hx, hz} = {ctx.pose.x + 2.0, ctx.pose.z}
    data = %{"equipment" => saddle(), "Tame" => {:byte, 1}}
    id = horse(ctx, "minecraft:camel", {hx, 64.0, hz}, data)
    client = mount(client, pid, id)
    client2 = mount(client2, pid2, id)

    {:ok, owner} = TestWorld.existing_owner(ctx.key)
    tnt = %{Body.primed_tnt(2) | velocity: {0.0, 0.0, 0.0}}
    :ok = Region.drop_items(owner, [Store.body_record(tnt, <<47::128>>, {hx + 5.0, 64.0, hz})])

    {motion, _} = Client.await(client, :play, "add_entity_motion", 2_000)
    assert {^id, motion} = Wire.take_varint(motion)
    assert {:ok, {x, _, _}} = Valimc.Protocol.PackedVelocity.decode(motion)
    assert x < -0.01
    # The mount itself is its client's to move, and who sits behind is told nothing.
    assert elem(entry(ctx.key).body.velocity, 0) == 0.0
    refute "add_entity_motion" in until_blast(client2)
  end

  # The packets a client reads up to the explosion's own.
  defp until_blast(client, seen \\ []) do
    {id, body, client} = Client.read(client)
    name = Valimc.Protocol.Data.name(:play, :clientbound, id)
    client = Client.auto_reply(client, :play, name, body)
    if name == "explode", do: seen, else: until_blast(client, [name | seen])
  end

  defp second(ctx, name \\ "Pillion") do
    other = TestPlayer.scope(name, {52_000, 960})
    Application.put_env(:valimc, :world_path, ctx.base)
    other = %{other | base: ctx.base, path: Valimc.Player.Storage.path(ctx.base, other.uuid)}
    TestPlayer.save(other, ctx.pose, Valimc.Menus.Inventory.new())
    other
  end

  defp dash(client, me) do
    jump = [Wire.varint(me), Wire.varint(@jump), Wire.varint(100)]
    Client.send_packet(client, :play, "player_command", jump)
  end

  test "two ride a camel over a border, which sits, dashes and changes its driver", ctx do
    {client, pid} = TestPlayer.login(ctx)
    {client2, pid2} = TestPlayer.login(second(ctx))
    {hx, hz} = {ctx.pose.x + 2.0, ctx.pose.z}
    # It sat down as the world began, and is down or up for good only once
    # the world is older than that takes.
    TestWait.until(fn -> Valimc.World.GameTick.current() > 60 end)
    data = %{"equipment" => saddle(), "LastPoseTick" => {:long, -1}, "Tame" => {:byte, 1}}
    id = horse(ctx, "minecraft:camel", {hx, 64.0, hz}, data)
    client = mount(client, pid, id)
    client2 = mount(client2, pid2, id)
    {me, other} = {player(pid).entity_id, player(pid2).entity_id}
    assert [{_, ^me, :player}, {_, ^other, :player}] = entry(ctx.key).body.players

    # Sitting it carries them lower, and does not dash.
    assert entry(ctx.key).body.data.pose == :sitting

    down = fn ->
      TestPlayer.tick(pid)
      player(pid).y < 64.5
    end

    TestWait.until(down)
    sat = player(pid).y
    dash(client, me)
    client = Client.barrier(client)
    refute entry(ctx.key).body.data.dash

    # A blow has it on its feet, its riders up with it.
    {:ok, owner} = TestWorld.existing_owner(ctx.key)
    source = Valimc.Living.DamageSource.new(:generic)
    {:ok, _} = Region.hurt_entity(owner, @horse, %{source: source, amount: 1.0, attacker: nil})
    TestWait.until(fn -> entry(ctx.key).body.data.pose == :standing end)
    TestWait.until(fn -> player(pid).y > sat + 1.0 end)

    # The first drives it over the border and dashes; the second goes along.
    client =
      Enum.reduce(1..12, client, fn i, client ->
        Process.sleep(20)
        drive(client, {hx + i * 0.3, 64.0, hz})
      end)

    TestWait.until(fn -> match?(%{entity: %{x: x}} when x == hx + 12 * 0.3, entry(ctx.east)) end)
    for p <- [pid, pid2], do: TestWait.until(fn -> player(p).vehicle.key == ctx.east end)
    assert [{_, ^me, _}, {_, ^other, _}] = entry(ctx.east).body.players
    dash(client, me)
    TestWait.until(fn -> entry(ctx.east).body.data.dash end)
    TestWait.until(fn -> not entry(ctx.east).body.data.dash end)

    # The first gets off, and the second drives.
    Client.send_packet(client, :play, "player_input", <<32>>)
    TestWait.until(fn -> player(pid).vehicle == nil end)
    assert [{_, ^other, _}] = entry(ctx.east).body.players
    # Its session is told who sits first, as its client is.
    TestWait.until(fn -> player(pid2).vehicle.passengers == [other] end)
    drive(client2, {hx + 3.9, 64.0, hz})
    TestWait.until(fn -> match?(%{entity: %{x: x}} when x == hx + 3.9, entry(ctx.east)) end)
    Client.close(client)
    Client.close(client2)
  end

  test "a nautilus gives its rider breath, dashes and swims over a border", ctx do
    {client, pid} = TestPlayer.login(ctx)
    {hx, hz} = {ctx.pose.x + 2.0, ctx.pose.z}
    owner = {:int_array, player(pid).uuid}
    data = %{"equipment" => saddle(), "Owner" => owner}
    id = horse(ctx, "minecraft:nautilus", {hx, 64.0, hz}, data)
    breath = Valimc.Data.EffectTypes.id("breath_of_the_nautilus")
    refute is_map_key(player(pid).living.effects, breath)
    client = mount(client, pid, id)
    TestPlayer.tick(pid)
    TestWait.until(fn -> is_map_key(player(pid).living.effects, breath) end)
    # Dolphins follow it on this one.
    TestWait.until(fn -> Valimc.Player.Riding.drives(player(pid)) == :nautilus end)

    dash(client, player(pid).entity_id)
    TestWait.until(fn -> entry(ctx.key).body.data.dash end)
    TestWait.until(fn -> not entry(ctx.key).body.data.dash end)

    client =
      Enum.reduce(1..12, client, fn i, client ->
        Process.sleep(20)
        drive(client, {hx + i * 0.3, 64.0, hz})
      end)

    TestWait.until(fn -> match?(%{entity: %{x: x}} when x == hx + 12 * 0.3, entry(ctx.east)) end)
    TestWait.until(fn -> player(pid).vehicle.key == ctx.east end)
    rode(pid, :nautilus_one_cm, 300..380)
    Client.send_packet(client, :play, "player_input", <<32>>)
    TestWait.until(fn -> player(pid).vehicle == nil end)
    Client.close(client)
  end

  test "four ride a happy ghast over a border, and it holds still for who stands on it", ctx do
    names = [nil, "Pillion", "Pillionb", "Pillionc"]

    riders =
      for name <- names, do: TestPlayer.login(if(name, do: second(ctx, name), else: ctx))

    {hx, hz} = {ctx.pose.x + 2.5, ctx.pose.z}
    worn = %{"id" => {:string, "minecraft:white_harness"}, "count" => {:int, 1}}
    data = %{"equipment" => {:compound, %{"body" => {:compound, worn}}}}
    id = horse(ctx, "minecraft:happy_ghast", {hx, 64.0, hz}, data)
    [{client, pid} | rest] = for {client, pid} <- riders, do: {mount(client, pid, id), pid}
    [_, _, _, _] = ids = for {_, pid} <- riders, do: player(pid).entity_id
    seated = fn key -> for {_, id, :player} <- entry(key).body.players, do: id end
    assert seated.(ctx.key) == ids

    # The first drives it over the border, the others with it.
    from = entry(ctx.key).entity

    client =
      Enum.reduce(1..12, client, fn i, client ->
        Process.sleep(20)
        drive(client, {from.x + i * 0.3, from.y + i * 0.1, from.z}, 0)
      end)

    x = from.x + 12 * 0.3
    TestWait.until(fn -> match?(%{entity: %{x: ^x}}, entry(ctx.east)) end)
    for {_, pid} <- riders, do: TestWait.until(fn -> player(pid).vehicle.key == ctx.east end)
    assert seated.(ctx.east) == ids

    # It gets off onto its back, where the ghast is solid and keeps still.
    Client.send_packet(client, :play, "player_input", <<32>>)
    TestWait.until(fn -> player(pid).vehicle == nil end)
    client = Client.barrier(client)
    assert seated.(ctx.east) == tl(ids)
    still = fn -> entry(ctx.east) end
    TestWait.until(fn -> still.().body.data.still_timeout == 10 end)
    %{entity: at} = still.()
    top = at.y + 4.0
    assert_in_delta player(pid).y, top, 1.0e-6
    under = {at.x - 0.3, top - 0.2, at.z - 0.3, at.x + 0.3, top + 1.6, at.z + 0.3}
    view = Valimc.World.View.new(Valimc.World.Dimension.current())

    solid = fn ->
      {:ok, boxes} = Valimc.World.EntityColliders.collect(view, under, player(pid).entity_id)
      Enum.any?(boxes, &(elem(&1, 4) == top))
    end

    TestWait.until(solid)
    # Nobody steers it meanwhile.
    [{second, _} | _] = rest
    drive(second, {at.x + 0.3, at.y, at.z}, 0)
    Process.sleep(1_000)
    assert %{body: %{data: %{still_timeout: 10}}, entity: %{x: ^x}} = still.()
    assert_in_delta player(pid).y, top, 1.0e-6
    for {client, _} <- [{client, pid} | rest], do: Client.close(client)
  end

  # VMC-097c: `HappyGhast.canBeCollidedWith`, over the border.
  test "two happy ghasts that carry someone do not pass through each other", ctx do
    {client, pid} = TestPlayer.login(ctx)
    {pillion, _} = TestPlayer.login(second(ctx, "Pillion"))
    worn = %{"id" => {:string, "minecraft:white_harness"}, "count" => {:int, 1}}
    data = %{"equipment" => {:compound, %{"body" => {:compound, worn}}}}
    {hx, hz} = {ctx.pose.x + 1.5, ctx.pose.z}
    id = horse(ctx, "minecraft:happy_ghast", {hx, 64.0, hz}, data)

    # Another a block before it, four wide, in the next section.
    {:ok, body} = Body.new("minecraft:happy_ghast")
    {patch, _} = EntityTag.read("minecraft:happy_ghast", data)
    body = EntityTag.apply(body, patch)
    {:ok, east} = TestWorld.owner(ctx.east)
    record = Store.body_record(put_in(body.mob.no_ai, true), <<48::128>>, {hx + 5.0, 64.0, hz})
    :ok = Region.drop_items(east, [record])

    other = fn ->
      store = Valimc.TestRegion.section(east).entities.store
      with {:ok, {_, id, _}} <- Store.find(store, <<48::128>>), do: store.entries[id]
    end

    %{entity: %{entity_id: blocker}} = other.()
    client = mount(client, pid, id)
    %{entity: %{x: x, y: y, z: z}} = entry(ctx.key)

    # Only one is ridden: it flies into the other.
    client = Enum.reduce(1..4, client, &drive(&2, {x + &1 * 0.3, y, z}, 0))
    TestWait.until(fn -> entry(ctx.key).entity.x == x + 4 * 0.3 end)
    client = Enum.reduce(3..0//-1, client, &drive(&2, {x + &1 * 0.3, y, z}, 0))
    TestWait.until(fn -> entry(ctx.key).entity.x == x end)

    interact(pillion, blocker)
    TestWait.until(fn -> other.().body.players != [] end)
    client = Enum.reduce(1..4, client, &drive(&2, {x + &1 * 0.3, y, z}, 0))
    Client.barrier(client)
    assert entry(ctx.key).entity.x in [x + 2 * 0.3, x + 3 * 0.3]
    assert entry(ctx.key).entity.x + 2.0 <= other.().entity.x - 2.0
  end
end
