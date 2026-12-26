defmodule Valimc.PlayerRidingConnectionTest do
  @moduledoc """
  Players in boats over the wire (VMC-046a2): one gets in before the cow the
  boat picked up, drives both across a section border, is put back when it
  moves too far and gets off by sneaking; two riders stay with their boat
  through a split and a merge of groups, a rider that leaves the game and the
  boat's end; two share a chest boat's menu (VMC-046a3). One puts a minecart
  on its rails, rides it over the border by its keys and falls with it, and
  opens and fuels the other kinds (VMC-046b2). A minecart takes a boat with
  its player along (VMC-046g).
  """
  use ExUnit.Case, async: false
  @moduletag :tcp
  alias Valimc.Entity.{Body, Store}
  alias Valimc.Player.Statistics
  alias Valimc.Protocol.Wire
  alias Valimc.TestClient, as: Client
  alias Valimc.{TestConn, TestPlayer, TestScope, TestWait, TestWorld}
  alias Valimc.World.Region

  @boat <<46::128>>
  @cow <<47::128>>
  @cart <<48::128>>
  # `ServerboundPlayerCommandPacket.Action.OPEN_INVENTORY`
  @open_inventory 5

  setup do
    ctx = TestPlayer.scope("Ride", {52_000, 900}, cleanup_radius: 2)
    {rx, rz} = ctx.key
    TestScope.isolate(TestScope.neighborhood(ctx.key, 2), item_simulation: true)
    # Near the section's eastern border.
    pose = %{ctx.pose | x: rx * 128 + 125.5, z: rz * 128 + 40.5}
    TestPlayer.save(ctx, pose, Valimc.Menus.Inventory.new())
    Map.merge(ctx, %{pose: pose, east: {rx + 1, rz}})
  end

  # Another player at the same place.
  defp second(ctx) do
    other = TestPlayer.scope("Rider", {52_000, 900})
    Application.put_env(:valimc, :world_path, ctx.base)
    other = %{other | base: ctx.base, path: Valimc.Player.Storage.path(ctx.base, other.uuid)}
    TestPlayer.save(other, ctx.pose, Valimc.Menus.Inventory.new())
    other
  end

  # One group holds what the player will see before it joins.
  defp gather(ctx) do
    {rx, rz} = ctx.key
    keys = for x <- rx..(rx + 1), z <- (rz - 1)..rz, do: {x, z}

    TestWait.until(fn ->
      owners = for key <- keys, do: TestWorld.owner(key)
      match?([_], Enum.uniq(for {:ok, {pid, _}} <- owners, do: pid))
    end)
  end

  defp boat(ctx, at, type \\ "minecraft:oak_boat", change \\ & &1) do
    {:ok, body} = Body.new(type)
    body = change.(body)
    {:ok, owner} = TestWorld.owner(ctx.key)
    :ok = Region.place_vehicle(owner, Store.body_record(%{body | yaw: -90.0}, @boat, at))
    TestWait.until(fn -> entry(ctx.key, @boat) end).entity.entity_id
  end

  # The entity `uuid` in section `key`, whichever group holds it.
  defp entry(key, uuid) do
    with {:ok, {pid, _}} <- TestWorld.existing_owner(key),
         %{sections: %{^key => %{resource: %{entities: %{store: store}}}}} <- :sys.get_state(pid),
         {:ok, {_, id, _}} <- Store.find(store, uuid) do
      store.entries[id]
    else
      _ -> nil
    end
  catch
    :exit, _ -> nil
  end

  defp player(pid), do: TestConn.state(pid).player
  defp group(pid), do: :sys.get_state(pid).owner

  defp interact(client, id, sneaking \\ 0) do
    use = [Wire.varint(id), Wire.varint(0), <<0, sneaking>>]
    Client.send_packet(client, :play, "interact", use)
  end

  defp click(client, menu, slot, action, button) do
    Client.send_packet(client, :play, "container_click", [
      Wire.varint(menu),
      <<0, slot::signed-16, button::signed-8>>,
      Wire.varint(Valimc.Protocol.ItemTypes.input_id(action)),
      <<0, 0>>
    ])
  end

  defp opened(client, pid) do
    {screen, client} = Client.await(client, :play, "open_screen")
    {menu, _} = Wire.take_varint(screen)
    assert %{kind: :vehicle, id: ^menu} = TestConn.state(pid).table_menu
    {client, menu}
  end

  defp chest(key) do
    for {slot, stack} <- entry(key, @boat).body.data.items, into: %{}, do: {slot, stack.count}
  end

  defp held(pid) do
    inventory = TestConn.state(pid).inventory
    stacks = [inventory.carried | Map.values(inventory.slots)]
    Enum.sum(for %{count: count} <- stacks, do: count)
  end

  defp drive(client, {x, y, z}) do
    move = <<x::float-64, y::float-64, z::float-64, -90.0::float-32, 0.0::float-32, 1>>

    client
    |> Client.send_packet(:play, "move_vehicle", move)
    |> Client.send_packet(:play, "client_tick_end", <<>>)
  end

  # As a client, which says where its boat is every tick, until it is there.
  defp drive_until(client, key, {x, _, _} = at) do
    TestWait.until(fn ->
      drive(client, at)
      match?(%{entity: %{x: ^x}}, entry(key, @boat))
    end)
  end

  # Reads until the vehicle `id` is said to carry `riders`.
  defp seated(client, id, riders) do
    {body, client} = Client.await(client, :play, "set_passengers")
    {vehicle, rest} = Wire.take_varint(body)
    {count, rest} = Wire.take_varint(rest)

    {found, <<>>} =
      Enum.map_reduce(List.duplicate(0, count), rest, fn _, r -> Wire.take_varint(r) end)

    if vehicle == id and found == riders, do: client, else: seated(client, id, riders)
  end

  defp ride(client, pid, id, riders) do
    interact(client, id)
    client |> seated(id, riders) |> confirmed(pid)
  end

  # The vehicle's tick may name the riders before the teleport to the seat arrives.
  defp confirmed(client, pid) do
    client = Client.barrier(client)
    TestWait.until(fn -> player(pid)[:vehicle] && not TestConn.state(pid).teleport_pending end)
    client
  end

  test "a rider drives a boat and its cow over a border and gets off by sneaking", ctx do
    gather(ctx)
    {client, pid} = TestPlayer.login(ctx)
    %{x: x, z: z} = ctx.pose
    {bx, bz} = {x + 1.5, z}
    id = boat(ctx, {bx, 64.0, bz})
    {:ok, cow} = Body.new("minecraft:cow")
    {:ok, owner} = TestWorld.owner(ctx.key)
    still = put_in(cow.mob.no_ai, true)
    :ok = Region.drop_items(owner, [Store.body_record(still, @cow, {bx, 64.0, bz + 1.1})])

    TestWait.until(fn -> match?([{@cow, _, :mob}], entry(ctx.key, @boat).body.passengers) end)
    cow_id = entry(ctx.key, @cow).entity.entity_id
    me = player(pid).entity_id
    client = ride(client, pid, id, [me, cow_id])

    # Facing east: the driver sits 0.2 before the middle, its feet at the
    # boat's third less its own 0.6.
    seat = player(pid)
    assert_in_delta seat.x, bx + 0.2, 1.0e-6
    assert_in_delta seat.y, 64.0 + 0.5625 / 3 - 0.6, 1.0e-6
    assert seat.pose == :standing

    # A move packet turns the rider and moves it nowhere.
    look = <<9.0::float-64, 9.0::float-64, 9.0::float-64, 45.0::float-32, 5.0::float-32, 1>>
    Client.send_packet(client, :play, "move_player_pos_rot", look)
    TestWait.until(fn -> player(pid).yaw == 45.0 end)
    assert_in_delta player(pid).x, bx + 0.2, 1.0e-6

    client =
      Enum.reduce(1..10, client, fn i, client ->
        Process.sleep(10)
        drive(client, {bx + i * 0.4, 64.0, bz})
      end)

    crossed =
      TestWait.until(fn ->
        with %{entity: %{x: x}} = boat when x == bx + 4.0 <- entry(ctx.east, @boat),
             %{} <- entry(ctx.east, @cow),
             do: boat
      end)

    assert entry(ctx.key, @boat) == nil and entry(ctx.key, @cow) == nil
    assert crossed.entity.entity_id == id
    assert [{_, ^me, :player}, {@cow, ^cow_id, :mob}] = crossed.body.passengers
    TestWait.until(fn -> player(pid).vehicle.key == ctx.east and player(pid).x > bx + 4.0 end)
    # Its driver moves with it (`getKnownMovement`), as a charge with a spear asks.
    assert_in_delta elem(player(pid).motion.known_movement, 0), 0.4, 1.0e-6
    TestWait.until(fn -> abs(entry(ctx.east, @cow).entity.x - (bx + 4.0 - 0.4)) < 1.0e-6 end)
    TestPlayer.tick(pid)
    assert Statistics.get(TestConn.state(pid), :boat_one_cm) in 395..405
    # Across the full boat, the way its id says.
    assert entry(ctx.east, @cow).body.yaw == if(rem(cow_id, 2) == 0, do: 0.0, else: 180.0)

    # Eleven blocks in a tick: the client's boat goes back.
    drive(client, {bx + 20.0, 64.0, bz})
    {back, client} = Client.await(client, :play, "move_vehicle")
    assert <<x::float-64, 64.0::float-64, ^bz::float-64, _::float-32, _::float-32>> = back
    assert x == bx + 4.0

    # Sneaking gets the driver off beside the boat, the way it looks.
    Client.send_packet(client, :play, "player_input", <<32>>)
    client = seated(client, id, [cow_id])
    {body, client} = Client.await(client, :play, "player_position")
    client = Client.auto_reply(client, :play, "player_position", body)
    TestWait.until(fn -> not TestConn.state(pid).teleport_pending end)
    off = player(pid)
    assert off.vehicle == nil and off.y == 64.0

    assert_in_delta max(abs(off.x - x), abs(off.z - bz)),
                    (1.375 * :math.sqrt(2) + 0.6) / 2,
                    1.0e-3

    assert [{@cow, _, :mob}] = entry(ctx.east, @boat).body.passengers

    # Nobody gets on again within three seconds (the parked clock stands still).
    interact(client, id)
    Client.barrier(client)
    assert player(pid).vehicle == nil
  end

  # VMC-053q3: `/ride` seats whom a click would not, `on` finds them, and a
  # boss bar named after the vehicle's rider reaches it.
  test "commands put a player in a boat from two sections away and get it off", ctx do
    gather(ctx)
    {client, pid} = TestPlayer.login(ctx)
    {rx, rz} = ctx.key
    at = {rx * 128 + 20.5, 64.0, rz * 128 - 30.5}
    {:ok, body} = Body.new("minecraft:oak_boat")
    {:ok, owner} = TestWorld.owner({rx, rz - 1})
    :ok = Region.place_vehicle(owner, Store.body_record(body, @boat, at))
    TestWait.until(fn -> entry({rx, rz - 1}, @boat) end)
    uuid = Valimc.Data.UUID.to_string(@boat)

    run = fn input ->
      source = %{Valimc.Commands.Source.rcon() | position: at}
      Valimc.Commands.run(source, input)
      Valimc.Commands.Source.collect(source)
    end

    assert run.("ride #{ctx.name} dismount") =~ "is not riding"
    hanging = "@e[type=ominous_item_spawner,limit=1]"
    run.("summon ominous_item_spawner ~ ~ ~ {spawn_item_after_ticks:100000L}")

    TestWait.until(fn ->
      run.("data get entity #{hanging} spawn_item_after_ticks") =~ "100000L"
    end)

    assert run.("ride #{ctx.name} mount #{hanging}") =~ "couldn't start riding"
    run.("kill #{hanging}")

    assert run.("ride #{ctx.name} mount #{uuid}") =~ "started riding"
    client = confirmed(client, pid)
    assert player(pid).vehicle.uuid == @boat
    assert [{_, _, :player}] = entry({rx, rz - 1}, @boat).body.passengers
    assert run.("ride #{ctx.name} mount #{uuid}") =~ "already riding"
    assert run.("ride #{uuid} mount #{ctx.name}") =~ "Players can't be ridden"
    assert run.("execute as #{ctx.name} on vehicle run tag @s add mine") =~ "Added tag"
    named = "execute as #{uuid} on controller run tag @s add driver"
    assert run.(named) =~ "Added tag 'driver' to #{ctx.name}"

    bar = "test:" <> String.downcase(ctx.name)
    on_exit(fn -> Valimc.World.BossBars.remove(bar) end)
    assert run.(~s(bossbar add #{bar} "Trip")) =~ "[Trip]"
    assert run.("bossbar set #{bar} players @a[tag=driver]") =~ "1 player"
    {_, client} = Client.await(client, :play, "boss_event")
    assert run.("bossbar get #{bar} players") =~ ctx.name

    assert run.("ride #{ctx.name} dismount") =~ "stopped riding"
    assert player(pid).vehicle == nil
    assert entry({rx, rz - 1}, @boat).body.passengers == []
    Client.barrier(client)
  end

  test "two riders stay with their boat between groups until one leaves and it breaks", ctx do
    keys = TestScope.neighborhood(ctx.key, 2)
    TestScope.isolate(keys, item_simulation: true, regionizer: false)
    {client, pid} = TestPlayer.login(ctx)
    {client2, pid2} = TestPlayer.login(second(ctx))
    id = boat(ctx, {ctx.pose.x, 64.0, ctx.pose.z + 1.5})
    [a, b] = for p <- [pid, pid2], do: player(p).entity_id
    client = ride(client, pid, id, [a])
    client2 = ride(client2, pid2, id, [a, b])
    client = seated(client, id, [a, b])
    # Dolphins follow the one who steers.
    drives = for p <- [pid, pid2], do: Valimc.Player.Riding.drives(player(p))
    assert drives == [:boat, nil]

    # The boat's section goes to another group and back: both go with it.
    source = group(pid)
    {:ok, {target, _}} = TestWorld.owner(ctx.east)
    {:ok, _} = Region.hand_over(source, target)
    TestWait.until(fn -> group(pid) == target and group(pid2) == target end)
    drive_until(client, ctx.key, {ctx.pose.x + 0.3, 64.0, ctx.pose.z + 1.5})
    TestWait.until(fn -> player(pid2).x < ctx.pose.x + 0.3 - 0.5 end)

    # The driver leaves the game: the passenger behind it drives now.
    Client.close(client)
    client2 = seated(client2, id, [b])
    TestWait.until(fn -> player(pid2).vehicle.passengers == [b] end)
    drive_until(client2, ctx.key, {ctx.pose.x + 0.6, 64.0, ctx.pose.z + 1.5})

    # The boat breaks under it: it stands where it sat.
    creative = %{creative: true, type: "minecraft:player", uuid: <<9::128>>}

    hit = %{
      source: Valimc.Living.DamageSource.new(:player_attack),
      amount: 1.0,
      attacker: creative
    }

    {:ok, owner} = TestWorld.existing_owner(ctx.key)
    {:ok, _} = Region.hurt_entity(owner, @boat, hit)
    client2 = seated(client2, id, [])
    {_, _} = Client.await(client2, :play, "player_position")
    last = TestWait.until(fn -> player(pid2).vehicle == nil && player(pid2) end)
    assert last.y == 64.0
    assert entry(ctx.key, @boat) == nil
  end

  test "two players share a chest boat's menu over a border until it breaks", ctx do
    gather(ctx)
    {client, pid} = TestPlayer.login(ctx)
    {client2, pid2} = TestPlayer.login(second(ctx))
    {bx, bz} = {ctx.pose.x + 1.5, ctx.pose.z}
    diamonds = %{0 => Valimc.Protocol.ItemStack.new("diamond", 3)}
    fill = &put_in(&1.data.items, diamonds)
    id = boat(ctx, {bx, 64.0, bz}, "minecraft:oak_chest_boat", fill)

    # One sneaks to it; the other gets in and opens it with its inventory key.
    interact(client, id, 1)
    {client, menu} = opened(client, pid)
    client2 = ride(client2, pid2, id, [player(pid2).entity_id])
    key = [Wire.varint(player(pid2).entity_id), Wire.varint(@open_inventory), Wire.varint(0)]
    Client.send_packet(client2, :play, "player_command", key)
    {client2, menu2} = opened(client2, pid2)

    # Both take the same stack: one has it, and both see where it went.
    click(client, menu, 0, "pickup", 0)
    TestWait.until(fn -> held(pid) == 3 end)
    click(client2, menu2, 0, "quick_move", 0)
    Client.barrier(client2)
    assert held(pid2) == 0 and chest(ctx.key) == %{}
    click(client, menu, 5, "pickup", 1)
    TestWait.until(fn -> chest(ctx.key) == %{5 => 1} end)
    TestPlayer.tick(pid2)
    TestWait.until(fn -> elem(TestConn.state(pid2).table_menu.view.slots, 5) != nil end)

    # Over the border both menus stay with it.
    drive_until(client2, ctx.east, {bx + 1.5, 64.0, bz})
    click(client, menu, 6, "pickup", 1)
    TestWait.until(fn -> chest(ctx.east) == %{5 => 1, 6 => 1} end)
    click(client2, menu2, 5, "quick_move", 0)
    TestWait.until(fn -> chest(ctx.east) == %{6 => 1} end)
    assert held(pid) == 1 and held(pid2) == 1

    creative = %{creative: true, type: "minecraft:player", uuid: <<9::128>>}

    hit = %{
      source: Valimc.Living.DamageSource.new(:player_attack),
      amount: 1.0,
      attacker: creative
    }

    {:ok, owner} = TestWorld.existing_owner(ctx.east)
    {:ok, _} = Region.hurt_entity(owner, @boat, hit)
    for p <- [pid, pid2], do: TestPlayer.tick(p)
    for c <- [client, client2], do: {_, _} = Client.await(c, :play, "container_close")
    assert TestConn.state(pid).table_menu == nil and TestConn.state(pid).inventory.carried == nil
  end

  test "a boat with its cow leaves the game with its player, through a crash, and comes back",
       ctx do
    gather(ctx)
    {client, pid} = TestPlayer.login(ctx)
    {bx, bz} = {ctx.pose.x + 1.0, ctx.pose.z}
    id = boat(ctx, {bx, 64.0, bz})
    {:ok, cow} = Body.new("minecraft:cow")
    {:ok, owner} = TestWorld.owner(ctx.key)
    still = put_in(cow.mob.no_ai, true)
    :ok = Region.drop_items(owner, [Store.body_record(still, @cow, {bx, 64.0, bz + 1.1})])
    TestWait.until(fn -> match?([{@cow, _, :mob}], entry(ctx.key, @boat).body.passengers) end)
    client = ride(client, pid, id, [player(pid).entity_id, entry(ctx.key, @cow).entity.entity_id])

    # Both leave the world with the player, whose file has them.
    leave = fn client ->
      Client.close(client)
      TestWait.until(fn -> Registry.lookup(Valimc.PlayerRegistry, ctx.uuid) == [] end)
    end

    crash = fn ->
      {:ok, {group, _}} = TestWorld.existing_owner(ctx.key)
      TestScope.kill(group)
      gather(ctx)
      {:ok, _} = TestWorld.owner(ctx.key)
    end

    saved = fn ->
      {:ok, _, state} = Valimc.Player.Storage.read(ctx.base, ctx.uuid)
      for %{uuid: uuid} <- state.root_vehicle || [], do: uuid
    end

    leave.(client)
    assert entry(ctx.key, @boat) == nil and entry(ctx.key, @cow) == nil
    crash.()
    assert entry(ctx.key, @boat) == nil and entry(ctx.key, @cow) == nil
    assert saved.() == [@boat, @cow]

    # Joining puts the player back in it, the cow behind.
    {client, pid} = TestPlayer.login(ctx)
    TestPlayer.tick(pid)
    TestWait.until(fn -> length((player(pid)[:vehicle] || %{passengers: []}).passengers) == 2 end)
    me = player(pid).entity_id
    assert [{_, ^me, :player}, {@cow, _, :mob}] = entry(ctx.key, @boat).body.passengers
    assert player(pid).root_vehicle == nil
    client = seated(client, player(pid).vehicle.id, player(pid).vehicle.passengers)
    client = confirmed(client, pid)
    drive_until(client, ctx.key, {bx + 0.5, 64.0, bz})

    # It is in the world and not in the file, also after a crash.
    leave.(client)
    assert saved.() == [@boat, @cow]
  end

  defp set(blocks) do
    for {key, cells} <-
          Enum.group_by(blocks, fn {{x, _, z}, _} ->
            {Integer.floor_div(x, 128), Integer.floor_div(z, 128)}
          end) do
      {:ok, owner} = TestWorld.owner(key)
      {:ok, observed} = Region.observe_blocks(owner, Enum.map(cells, &elem(&1, 0)))
      {:ok, _} = Region.set_blocks(owner, observed.fence, Map.new(cells))
    end
  end

  defp survival(ctx) do
    Map.merge(ctx.pose, %{
      game_mode: Valimc.Player.GameMode.new(:survival),
      abilities: Valimc.Player.Abilities.for_mode(:survival)
    })
  end

  defp use_on(client, position, sequence) do
    Client.send_packet(client, :play, "use_item_on", [
      Wire.varint(0),
      Wire.position(position),
      Wire.varint(1),
      <<0.5::float-32, 0.1::float-32, 0.5::float-32, 0, 0>>,
      Wire.varint(sequence)
    ])
  end

  defp minecart(key) do
    {:ok, {pid, _}} = TestWorld.existing_owner(key)
    entries = :sys.get_state(pid).sections[key].resource.entities.store.entries

    Enum.find_value(entries, fn {_, entry} ->
      if match?(%{body: %{type: "minecraft:minecart"}}, entry), do: entry
    end)
  end

  test "a player rides its minecart over a border by its keys, and falls with it", ctx do
    inventory =
      Valimc.Menus.Inventory.new()
      |> Valimc.Menus.Inventory.put(36, Valimc.Protocol.ItemStack.new("minecart"))

    TestPlayer.save(ctx, %{survival(ctx) | y: 72.0}, inventory)
    gather(ctx)
    {x, z} = {floor(ctx.pose.x) + 1, floor(ctx.pose.z)}
    rail = Valimc.Data.Blocks.state("powered_rail", %{"shape" => "east_west"})
    power = Valimc.Data.Blocks.default_state("redstone_block")
    stone = Valimc.Data.Blocks.default_state("stone")
    # Eight blocks above the ground, which it falls to at their end.
    set(for dx <- -2..0, dz <- -1..1, dz != 0 or dx != 0, do: {{x + dx, 71, z + dz}, stone})
    set(for dx <- 0..6, do: {{x + dx, 71, z}, power})
    set(for dx <- 0..6, do: {{x + dx, 72, z}, rail})
    {client, pid} = TestPlayer.login(ctx)

    # On stone it does nothing, on the rail it stands in its middle.
    use_on(client, {x, 71, z + 1}, 1)
    use_on(client, {x, 72, z}, 2)
    cart = TestWait.until(fn -> minecart(ctx.key) end)
    TestWait.until(fn -> held(pid) == 0 end)
    assert_in_delta cart.entity.x, x + 0.5, 1.0e-9
    assert_in_delta cart.entity.y, 72.0625, 1.0e-3
    id = cart.entity.entity_id
    client = ride(client, pid, id, [player(pid).entity_id])
    assert_in_delta player(pid).y, cart.entity.y + 0.1875 - 0.6, 0.01

    # Its forward key, facing east, starts it on the powered rails.
    look = <<0.0::float-64, 0.0::float-64, 0.0::float-64, -90.0::float-32, 0.0::float-32, 1>>
    Client.send_packet(client, :play, "move_player_pos_rot", look)
    Client.send_packet(client, :play, "player_input", <<1>>)
    TestWait.until(fn -> minecart(ctx.east) end)
    TestWait.until(fn -> player(pid).vehicle.key == ctx.east end)
    assert [{_, _, :player}] = minecart(ctx.east).body.passengers
    TestPlayer.tick(pid)
    assert Statistics.get(TestConn.state(pid), :minecart_one_cm) > 100

    # Its fall is its rider's.
    TestWait.until(fn -> player(pid).living.health.value < 20.0 end)
    assert player(pid).y < 65.0 and player(pid).vehicle != nil

    # It breaks under its rider, who stands beside it.
    creative = %{creative: true, type: "minecraft:player", uuid: <<9::128>>}

    hit = %{
      source: Valimc.Living.DamageSource.new(:player_attack),
      amount: 1.0,
      attacker: creative
    }

    {:ok, owner} = TestWorld.existing_owner(ctx.east)
    {:ok, _} = Region.hurt_entity(owner, minecart(ctx.east).entity.uuid, hit)
    seated(client, id, [])
    TestWait.until(fn -> player(pid).vehicle == nil end)
    assert minecart(ctx.east) == nil
  end

  test "a player opens a chest minecart and fuels a furnace minecart", ctx do
    inventory =
      Valimc.Menus.Inventory.new()
      |> Valimc.Menus.Inventory.put(36, Valimc.Protocol.ItemStack.new("coal", 2))

    TestPlayer.save(ctx, survival(ctx), inventory)
    gather(ctx)
    {client, pid} = TestPlayer.login(ctx)
    at = {ctx.pose.x + 1.5, 64.0, ctx.pose.z}
    diamonds = %{0 => Valimc.Protocol.ItemStack.new("diamond", 3)}
    fill = &put_in(&1.data.items, diamonds)
    id = boat(ctx, at, "minecraft:chest_minecart", fill)
    interact(client, id)
    {client, menu} = opened(client, pid)
    click(client, menu, 0, "quick_move", 0)
    TestWait.until(fn -> held(pid) == 5 end)
    assert chest(ctx.key) == %{}
    {:ok, owner} = TestWorld.owner(ctx.key)
    assert {:ok, 1} = Region.kill_entities(owner, [@boat])
    TestPlayer.tick(pid)
    {_, client} = Client.await(client, :play, "container_close")

    id = boat(ctx, at, "minecraft:furnace_minecart")
    interact(client, id)
    TestWait.until(fn -> entry(ctx.key, @boat).body.data.fuel > 0 end)
    TestWait.until(fn -> held(pid) == 4 end)
    assert entry(ctx.key, @boat).body.data.push_x != 0.0
    assert player(pid)[:vehicle] == nil
  end

  # VMC-046b3
  test "a hopper minecart shows its five slots, a game master writes a minecart's command", ctx do
    gather(ctx)
    {client, pid} = TestPlayer.login(ctx)
    at = {ctx.pose.x + 1.5, 64.0, ctx.pose.z}
    apples = %{4 => Valimc.Protocol.ItemStack.new("apple", 5)}
    fill = &put_in(&1.data, %{&1.data | items: apples, enabled: false})
    id = boat(ctx, at, "minecraft:hopper_minecart", fill)
    interact(client, id)
    {client, menu} = opened(client, pid)
    before = held(pid)
    click(client, menu, 4, "quick_move", 0)
    TestWait.until(fn -> held(pid) == before + 5 end)
    assert chest(ctx.key) == %{}
    {:ok, owner} = TestWorld.owner(ctx.key)
    assert {:ok, 1} = Region.kill_entities(owner, [@boat])
    TestPlayer.tick(pid)
    {_, client} = Client.await(client, :play, "container_close")

    id = boat(ctx, at, "minecraft:command_block_minecart")
    data = fn -> entry(ctx.key, @boat).body.data end
    write = &[Wire.varint(id), Wire.string(&1), <<0>>]
    Client.send_packet(client, :play, "set_command_minecart", write.("say hi"))
    TestWait.until(fn -> data.().command == "say hi" end)
    assert %{track: false, output: nil} = data.()
    # Only in creative mode.
    Client.send_packet(client, :play, "chat_command", Wire.string("gamemode survival"))
    TestWait.until(fn -> not TestConn.state(pid).inventory.infinite_materials end)
    Client.send_packet(client, :play, "set_command_minecart", write.("say no"))
    TestPlayer.tick(pid)
    assert data.().command == "say hi"
    # Nobody gets in.
    interact(client, id)
    TestPlayer.tick(pid)
    assert player(pid)[:vehicle] == nil
  end

  test "a player in a boat goes over a border and out of the game with its minecart", ctx do
    gather(ctx)
    {x, z} = {floor(ctx.pose.x) + 1, floor(ctx.pose.z)}
    rail = Valimc.Data.Blocks.state("rail", %{"shape" => "east_west"})
    set(for dx <- -3..8, do: {{x + dx, 64, z}, rail})
    {client, pid} = TestPlayer.login(ctx)
    id = boat(ctx, {x + 0.5, 64.0, z + 0.5})
    client = ride(client, pid, id, [player(pid).entity_id])

    {:ok, body} = Body.new("minecraft:minecart")
    {:ok, owner} = TestWorld.owner(ctx.key)

    record =
      Store.body_record(%{body | velocity: {0.4, 0.0, 0.0}}, @cart, {x - 1.5, 64.0625, z + 0.5})

    :ok = Region.place_vehicle(owner, record)
    cart = TestWait.until(fn -> entry(ctx.key, @cart) end).entity.entity_id
    client = seated(client, cart, [id])
    TestWait.until(fn -> player(pid).vehicle.carried end)

    # Nobody steers it, and it goes with the minecart.
    drive(client, {x + 0.5, 64.0, z + 3.5})
    TestWait.until(fn -> entry(ctx.east, @cart) && player(pid).vehicle.key == ctx.east end)
    assert [{@boat, ^id, :boat}] = entry(ctx.east, @cart).body.passengers
    assert entry(ctx.east, @boat).entity.z == z + 0.5

    # It leaves the world with the player, and comes back.
    Client.close(client)
    TestWait.until(fn -> Registry.lookup(Valimc.PlayerRegistry, ctx.uuid) == [] end)
    assert entry(ctx.east, @cart) == nil and entry(ctx.east, @boat) == nil
    {:ok, _, state} = Valimc.Player.Storage.read(ctx.base, ctx.uuid)
    assert for(%{uuid: uuid} <- state.root_vehicle, do: uuid) == [@cart, @boat]

    {client, pid} = TestPlayer.login(ctx)
    TestPlayer.tick(pid)
    TestWait.until(fn -> player(pid)[:vehicle] end)
    assert %{uuid: @boat, carried: true, key: key} = player(pid).vehicle
    me = player(pid).entity_id
    assert [{_, ^me, :player}] = entry(key, @boat).body.passengers
    assert [{@boat, _, :boat}] = entry(key, @cart).body.passengers
    Client.close(client)
  end
end
