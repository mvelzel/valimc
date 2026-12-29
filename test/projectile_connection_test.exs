defmodule Valimc.ProjectileConnectionTest do
  @moduledoc """
  Projectiles through a connection (VMC-037o): a fully drawn bow's arrow
  hurts a zombie, a mob's arrow (`mob_shoot`, VMC-043b's skeletons) hurts
  the player, and an ender pearl landing in another group brings its
  thrower there with the pearl's damage.
  """
  use ExUnit.Case, async: false
  @moduletag :tcp
  @moduletag timeout: 180_000

  alias Valimc.Commands.Source
  alias Valimc.Entity.{Body, Projectile, Store}
  alias Valimc.Menus.Inventory
  alias Valimc.Player.Food
  alias Valimc.Protocol.{ItemStack, ItemTypes, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.TestPlayer
  alias Valimc.World.Region

  setup do
    ctx = TestPlayer.scope("Projectile", {151_000, 993}, survival: {2, false})
    Valimc.TestScope.isolate(Valimc.TestScope.neighborhood(ctx.key), item_simulation: true)
    TestPlayer.night()
    ctx
  end

  defp save(ctx, inventory) do
    player = %{
      living: %Valimc.Living{
        freezing: %Valimc.Living.Freezing{},
        health: %Valimc.Living.Health{value: 20.0},
        air_supply: 300,
        effects: %{},
        absorption: 0.0
      },
      x: ctx.pose.x,
      y: 64.0,
      z: ctx.pose.z,
      yaw: -90.0,
      pitch: 0.0,
      game_mode: Valimc.Player.GameMode.new(:survival),
      abilities: Valimc.Player.Abilities.for_mode(:survival),
      motion: %Valimc.Player.Motion{},
      last_death: nil,
      food: %Food{}
    }

    TestPlayer.save(ctx, player, inventory)
  end

  defp store(owner), do: Valimc.TestRegion.section(owner).entities.store

  # Up to the entity data `payload`.
  defp await_data(client, payload) do
    payload = IO.iodata_to_binary(payload)

    case Client.await(client, :play, "set_entity_data") do
      {^payload, client} -> {payload, client}
      {_, client} -> await_data(client, payload)
    end
  end

  defp health(owner, uuid) do
    {:ok, {_, id, _}} = Store.find(store(owner), uuid)
    Valimc.TestBodies.body(store(owner).entries[id]).mob.living.health.value
  end

  test "a drawn bow's arrow hurts a zombie, and a mob's arrow hurts the player", ctx do
    bow = ItemStack.new("bow")
    save(ctx, %Inventory{slots: %{36 => bow, 9 => ItemStack.new("arrow", 16)}})
    {client, pid} = TestPlayer.login(ctx)

    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    {:ok, zombie} = Body.new("minecraft:zombie")
    uuid = <<6::128>>
    position = {ctx.pose.x + 6.0, 64.0, ctx.pose.z}
    :ok = Region.drop_items(owner, [Store.body_record(%{zombie | yaw: 90.0}, uuid, position)])
    {_, client} = Client.await(client, :play, "add_entity")

    # Drawn for a full second (facing east, at the zombie's middle), then released.
    use =
      IO.iodata_to_binary([Wire.varint(0), Wire.varint(1), <<-90.0::float-32, 8.0::float-32>>])

    Client.send_packet(client, :play, "use_item", use)
    Valimc.TestWait.until(fn -> match?(%{kind: :bow}, TestPlayer.state(pid).active_use) end)
    TestPlayer.ticks(pid, 21)

    release =
      IO.iodata_to_binary([
        Wire.varint(ItemTypes.action_id("release_use_item")),
        Wire.position({0, 0, 0}),
        <<0>>,
        Wire.varint(2)
      ])

    Client.send_packet(client, :play, "player_action", release)
    Valimc.TestWait.until(fn -> health(owner, uuid) < 20.0 end)

    state = TestPlayer.state(pid)
    assert state.inventory.slots[9].count == 15
    assert state.inventory.slots[36].components["minecraft:damage"] == 1

    # The zombie shoots back (as a skeleton's ranged goal will) until one lands.
    target = {ctx.pose.x, 64.0, ctx.pose.z, 1.8}

    assert Enum.any?(1..8, fn _ ->
             Valimc.TestRegion.replace_section(owner, fn section ->
               {:ok, section} = Valimc.World.Section.Shots.mob_shoot(section, uuid, target)
               section
             end)

             Process.sleep(500)
             TestPlayer.living(pid).health.value < 20.0
           end)
  end

  # A shooter who is a player had no entity type, which threw the player struck off the server.
  test "an arrow a breeze turns back strikes the player who shot it", ctx do
    slots = %{36 => ItemStack.new("bow"), 9 => ItemStack.new("arrow", 16)}
    save(ctx, %Inventory{slots: slots})
    {client, pid} = TestPlayer.login(ctx)
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    {:ok, breeze} = Body.new("minecraft:breeze")
    breeze = put_in(breeze.mob.no_ai, true)
    at = {ctx.pose.x + 4.0, 64.0, ctx.pose.z}
    :ok = Region.drop_items(owner, [Store.body_record(breeze, <<7::128>>, at)])
    {_, client} = Client.await(client, :play, "add_entity")

    shoot = fn client ->
      use = [Wire.varint(0), Wire.varint(1), <<-90.0::float-32, 8.0::float-32>>]
      Client.send_packet(client, :play, "use_item", IO.iodata_to_binary(use))
      Valimc.TestWait.until(fn -> match?(%{kind: :bow}, TestPlayer.state(pid).active_use) end)
      TestPlayer.ticks(pid, 21)
      action = Wire.varint(ItemTypes.action_id("release_use_item"))
      release = [action, Wire.position({0, 0, 0}), <<0>>, Wire.varint(2)]
      Client.send_packet(client, :play, "player_action", IO.iodata_to_binary(release))
      Process.sleep(400)
      TestPlayer.living(pid).health.value < 20.0
    end

    assert Enum.any?(1..12, fn _ -> shoot.(client) end)
    assert Process.alive?(pid)
  end

  test "a wind charge at the feet throws its player up, who falls back unhurt (VMC-043m5)", ctx do
    save(ctx, %Inventory{slots: %{36 => ItemStack.new("wind_charge", 3)}})
    {client, pid} = TestPlayer.login(ctx)
    down = [Wire.varint(0), Wire.varint(1), <<-90.0::float-32, 90.0::float-32>>]
    Client.send_packet(client, :play, "use_item", IO.iodata_to_binary(down))
    {motion, client} = Client.await(client, :play, "add_entity_motion", 5_000)
    {_, motion} = Wire.take_varint(motion)
    {:ok, {_, ky, _}} = Valimc.Protocol.PackedVelocity.decode(motion)
    {body, client} = Client.await(client, :play, "explode", 5_000)

    <<_x::float-64, y::float-64, _z::float-64, radius::float-32, _::binary>> = body

    assert_in_delta y, 64.25, 1.0e-9
    assert_in_delta radius, 1.2, 1.0e-6
    assert ky > 0.5

    # It waits half a second for the next one.
    Client.send_packet(client, :play, "use_item", IO.iodata_to_binary(down))
    TestPlayer.ticks(pid, 1)
    state = TestPlayer.state(pid)
    assert state.inventory.slots[36].count == 2
    assert state.player.living.health.value == 20.0
    assert {from, grace} = state.player.impulse
    assert from == 64.0 and grace > 0

    alias Valimc.Player.Impulse
    player = state.player
    # Down to where it was thrown from nothing counts, below that only the rest.
    assert {+0.0, %{} = done} = Impulse.landed(player, 6.0)
    refute is_map_key(done, :impulse)
    assert {4.0, _} = Impulse.landed(%{player | y: 60.0}, 10.0)
    assert {10.0, _} = Impulse.landed(done, 10.0)
  end

  test "a player's arrow flies past a player it may not harm (VMC-052b)", ctx do
    alias Valimc.World.GameRules
    save(ctx, %Inventory{})
    {client, pid} = TestPlayer.login(ctx)
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    on_exit(fn -> GameRules.set(:pvp, true) end)

    shoot = fn uuid ->
      shooter = %{uuid: <<77::128>>, id: 900_077, player: true, type: "minecraft:player"}
      arrow = Projectile.new("minecraft:arrow", shooter)
      arrow = %{arrow | velocity: {1.5, 0.0, 0.0}, no_gravity: true}
      at = {ctx.pose.x - 4.0, 65.0, ctx.pose.z}
      :ok = Region.drop_items(owner, [Store.body_record(arrow, uuid, at)])
    end

    GameRules.set(:pvp, false)
    shoot.(<<71::128>>)

    Valimc.TestWait.until(fn ->
      with {:ok, {_, id, _}} <- Store.find(store(owner), <<71::128>>),
           do: store(owner).entries[id].entity.x > ctx.pose.x + 2.0,
           else: (_ -> false)
    end)

    assert TestPlayer.living(pid).health.value == 20.0

    GameRules.set(:pvp, true)
    shoot.(<<72::128>>)
    Valimc.TestWait.until(fn -> TestPlayer.living(pid).health.value < 20.0 end)

    # It stays in them for 20 * 29 ticks, to be seen (VMC-097a).
    alias Valimc.Player.{Lodged, Packets}
    lodged = fn -> TestPlayer.state(pid).player end
    assert Lodged.counts(lodged.()) == {1, 0}
    {_, shown} = Packets.player_lodged(lodged.())
    assert {_, client} = await_data(client, shown)
    TestPlayer.ticks(pid, 581)
    assert Lodged.counts(lodged.()) == {0, 0}
    {_, gone} = Packets.player_lodged(lodged.())
    assert {_, _client} = await_data(client, gone)
  end

  test "a crystal teleports, a fireball keeps its power, a landed block shows (VMC-097a)", ctx do
    save(ctx, %Inventory{})
    {client, _pid} = TestPlayer.login(ctx)
    {x, z} = {floor(ctx.pose.x), floor(ctx.pose.z)}

    run = fn input ->
      source = %{Source.rcon() | dimension: :overworld, position: {x + 0.5, 64.0, z + 0.5}}
      Valimc.Commands.run(source, input)
      Source.collect(source)
    end

    assert run.("summon end_crystal ~3 ~ ~ {Tags:[crystal]}") =~ "Summoned"
    {body, client} = Client.await(client, :play, "add_entity")
    {id, _} = Wire.take_varint(body)
    assert run.("tp @e[tag=crystal,limit=1] ~3 ~2 ~1") =~ "Teleported"
    {body, client} = Client.await(client, :play, "teleport_entity")
    assert {^id, <<cx::float-64, cy::float-64, cz::float-64, _::binary>>} = Wire.take_varint(body)
    assert {cx, cy, cz} == {x + 3.5, 66.0, z + 1.5}

    ball = "{Motion:[0d,0.2d,0d],acceleration_power:0.2d}"
    assert run.("summon fireball ~ ~10 ~3 #{ball}") =~ "Summoned"
    {body, client} = Client.await(client, :play, "projectile_power")
    assert {_, <<0.2::float-64>>} = Wire.take_varint(body)

    assert run.("setblock ~-2 ~3 ~ sand") =~ "Changed"

    {<<at::binary-8, state::binary>>, _client} =
      Client.await(client, :play, "add_transient_block")

    assert at == IO.iodata_to_binary(Wire.position({x - 2, 64, z}))
    assert {sand, ""} = Wire.take_varint(state)
    assert sand == Valimc.Data.Blocks.default_state("sand")
  end

  test "a crossbow charges and shoots its arrow; a snowball is thrown", ctx do
    inventory = %Inventory{
      slots: %{
        36 => ItemStack.new("crossbow"),
        37 => ItemStack.new("snowball", 4),
        9 => ItemStack.new("arrow", 2)
      }
    }

    save(ctx, inventory)
    {client, pid} = TestPlayer.login(ctx)
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)

    use =
      IO.iodata_to_binary([Wire.varint(0), Wire.varint(1), <<-90.0::float-32, 0.0::float-32>>])

    # 25 ticks of charge load an arrow into the crossbow.
    Client.send_packet(client, :play, "use_item", use)
    Valimc.TestWait.until(fn -> match?(%{kind: :crossbow}, TestPlayer.state(pid).active_use) end)
    TestPlayer.ticks(pid, 27)

    Valimc.TestWait.until(fn ->
      match?(
        [%ItemStack{}],
        TestPlayer.state(pid).inventory.slots[36].components["minecraft:charged_projectiles"]
      )
    end)

    assert TestPlayer.state(pid).inventory.slots[9].count == 1

    release =
      IO.iodata_to_binary([
        Wire.varint(ItemTypes.action_id("release_use_item")),
        Wire.position({0, 0, 0}),
        <<0>>,
        Wire.varint(2)
      ])

    Client.send_packet(client, :play, "player_action", release)
    Client.send_packet(client, :play, "use_item", use)

    arrows = fn ->
      for {_, %{body: %Body{type: "minecraft:arrow"} = body}} <- store(owner).entries, do: body
    end

    Valimc.TestWait.until(fn -> arrows.() != [] end)
    [arrow] = arrows.()
    assert arrow.data.crit and arrow.data.sound == "minecraft:item.crossbow.hit"

    assert TestPlayer.state(pid).inventory.slots[36].components["minecraft:charged_projectiles"] ==
             []

    # The snowball in the next slot.
    Client.send_packet(client, :play, "set_carried_item", <<1::16>>)
    Valimc.TestWait.until(fn -> TestPlayer.state(pid).inventory.selected == 1 end)
    Client.send_packet(client, :play, "use_item", use)
    Valimc.TestWait.until(fn -> TestPlayer.state(pid).inventory.slots[37].count == 3 end)
  end

  test "a Multishot, Quick Charge III crossbow loads three arrows from one in ten ticks (VMC-037q)",
       ctx do
    crossbow = %{
      ItemStack.new("crossbow")
      | components: %{
          "minecraft:enchantments" => %{"minecraft:multishot" => 1, "minecraft:quick_charge" => 3}
        }
    }

    save(ctx, %Inventory{slots: %{36 => crossbow, 9 => ItemStack.new("arrow", 2)}})
    {client, pid} = TestPlayer.login(ctx)
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)

    use =
      IO.iodata_to_binary([Wire.varint(0), Wire.varint(1), <<-90.0::float-32, 0.0::float-32>>])

    Client.send_packet(client, :play, "use_item", use)
    Valimc.TestWait.until(fn -> match?(%{kind: :crossbow}, TestPlayer.state(pid).active_use) end)
    TestPlayer.ticks(pid, 11)

    loaded = fn ->
      TestPlayer.state(pid).inventory.slots[36].components["minecraft:charged_projectiles"]
    end

    Valimc.TestWait.until(fn -> match?([_, _, _], loaded.()) end)
    [first, second, third] = loaded.()
    refute Map.has_key?(first.components, "minecraft:intangible_projectile")
    assert Map.has_key?(second.components, "minecraft:intangible_projectile")
    assert Map.has_key?(third.components, "minecraft:intangible_projectile")
    assert TestPlayer.state(pid).inventory.slots[9].count == 1

    release =
      IO.iodata_to_binary([
        Wire.varint(ItemTypes.action_id("release_use_item")),
        Wire.position({0, 0, 0}),
        <<0>>,
        Wire.varint(2)
      ])

    Client.send_packet(client, :play, "player_action", release)
    Client.send_packet(client, :play, "use_item", use)

    arrows = fn ->
      for {_, %{body: %Body{type: "minecraft:arrow"} = body}} <- store(owner).entries, do: body
    end

    Valimc.TestWait.until(fn -> length(arrows.()) == 3 end)
    # Three shots wear the crossbow by three.
    assert TestPlayer.state(pid).inventory.slots[36].components["minecraft:damage"] == 3
    _ = client
  end

  test "an Infinity, Flame, Power V bow keeps its arrow and shoots it burning (VMC-037q)", ctx do
    bow = %{
      ItemStack.new("bow")
      | components: %{
          "minecraft:enchantments" => %{
            "minecraft:infinity" => 1,
            "minecraft:flame" => 1,
            "minecraft:power" => 5
          }
        }
    }

    save(ctx, %Inventory{slots: %{36 => bow, 9 => ItemStack.new("arrow", 1)}})
    {client, pid} = TestPlayer.login(ctx)
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)

    use =
      IO.iodata_to_binary([Wire.varint(0), Wire.varint(1), <<-90.0::float-32, 0.0::float-32>>])

    Client.send_packet(client, :play, "use_item", use)
    Valimc.TestWait.until(fn -> match?(%{kind: :bow}, TestPlayer.state(pid).active_use) end)
    TestPlayer.ticks(pid, 21)

    release =
      IO.iodata_to_binary([
        Wire.varint(ItemTypes.action_id("release_use_item")),
        Wire.position({0, 0, 0}),
        <<0>>,
        Wire.varint(2)
      ])

    Client.send_packet(client, :play, "player_action", release)

    arrows = fn ->
      for {_, %{body: %Body{type: "minecraft:arrow"} = body}} <- store(owner).entries, do: body
    end

    Valimc.TestWait.until(fn -> arrows.() != [] end)
    [arrow] = arrows.()
    assert Projectile.burning?(arrow)
    assert arrow.data.pickup == :creative_only
    assert arrow.data.weapon.components["minecraft:enchantments"]["minecraft:power"] == 5
    assert TestPlayer.state(pid).inventory.slots[9].count == 1
    _ = client
  end

  test "a Loyalty trident thrown at the ground comes back to its thrower (VMC-037q)", ctx do
    trident = %{
      ItemStack.new("trident")
      | components: %{"minecraft:enchantments" => %{"minecraft:loyalty" => 3}}
    }

    save(ctx, %Inventory{slots: %{36 => trident}})
    {client, pid} = TestPlayer.login(ctx)
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)

    # Raised for half a second, looking almost straight down, then thrown.
    use =
      IO.iodata_to_binary([Wire.varint(0), Wire.varint(1), <<-90.0::float-32, 80.0::float-32>>])

    Client.send_packet(client, :play, "use_item", use)
    Valimc.TestWait.until(fn -> match?(%{kind: :trident}, TestPlayer.state(pid).active_use) end)
    TestPlayer.ticks(pid, 11)

    release =
      IO.iodata_to_binary([
        Wire.varint(ItemTypes.action_id("release_use_item")),
        Wire.position({0, 0, 0}),
        <<0>>,
        Wire.varint(2)
      ])

    Client.send_packet(client, :play, "player_action", release)

    tridents = fn ->
      for {_, %{body: %Body{type: "minecraft:trident"} = body}} <- store(owner).entries, do: body
    end

    Valimc.TestWait.until(fn -> tridents.() != [] end)
    [thrown] = tridents.()
    assert thrown.data.loyalty == 3
    assert TestPlayer.state(pid).inventory.slots[36] == nil

    # Stuck, it turns back after four ticks and its thrower takes it.
    Valimc.TestWait.until(
      fn -> match?(%{}, TestPlayer.state(pid).inventory.slots[36]) end,
      20_000
    )

    returned = TestPlayer.state(pid).inventory.slots[36]
    assert returned.components["minecraft:damage"] == 1
    assert tridents.() == []
    _ = client
  end

  # VMC-034z: with a spectral arrow, which is a body of its own.
  test "an arrow shot into the ground is seen as what it is and picked up again", ctx do
    arrows = ItemStack.new("spectral_arrow", 2)
    save(ctx, %Inventory{slots: %{36 => ItemStack.new("bow"), 9 => arrows}})
    {client, pid} = TestPlayer.login(ctx)

    # Drawn fully, looking a little ahead of the feet.
    use =
      IO.iodata_to_binary([Wire.varint(0), Wire.varint(1), <<-90.0::float-32, 80.0::float-32>>])

    Client.send_packet(client, :play, "use_item", use)
    Valimc.TestWait.until(fn -> match?(%{kind: :bow}, TestPlayer.state(pid).active_use) end)
    TestPlayer.ticks(pid, 21)

    release =
      IO.iodata_to_binary([
        Wire.varint(ItemTypes.action_id("release_use_item")),
        Wire.position({0, 0, 0}),
        <<0>>,
        Wire.varint(2)
      ])

    Client.send_packet(client, :play, "player_action", release)
    Valimc.TestWait.until(fn -> TestPlayer.state(pid).inventory.slots[9].count == 1 end)
    {spawn, _} = Client.await(client, :play, "add_entity", 3_000)
    {_, <<_uuid::128, spawn::binary>>} = spawn |> IO.iodata_to_binary() |> Wire.take_varint()
    {type, _} = Wire.take_varint(spawn)
    assert type == Valimc.Data.EntityTypes.id("minecraft:spectral_arrow")
    Valimc.TestWait.until(fn -> TestPlayer.state(pid).inventory.slots[9] == arrows end)
  end

  test "a thrown ender pearl brings its thrower where it lands", ctx do
    save(ctx, %Inventory{slots: %{36 => ItemStack.new("ender_pearl", 2)}})
    {client, pid} = TestPlayer.login(ctx)
    start = TestPlayer.state(pid).player

    # Facing east and down: it lands a few blocks away on the floor.
    use =
      IO.iodata_to_binary([Wire.varint(0), Wire.varint(1), <<-90.0::float-32, 40.0::float-32>>])

    Client.send_packet(client, :play, "use_item", use)
    Valimc.TestWait.until(fn -> TestPlayer.state(pid).inventory.slots[36].count == 1 end)
    Valimc.TestWait.until(fn -> TestPlayer.state(pid).player.x - start.x > 1.0 end)
    Valimc.TestWait.until(fn -> TestPlayer.living(pid).health.value == 15.0 end)
  end

  test "an ender pearl landing in another group brings its thrower there", ctx do
    save(ctx, %Inventory{slots: %{}})
    {_client, pid} = TestPlayer.login(ctx)
    {rx, rz} = ctx.key
    far = {rx + 2, rz}
    Valimc.TestScope.isolate([far], item_simulation: true)

    on_exit(fn ->
      # The destination now hosts the player and its view's neighbours.
      Valimc.TestScope.stop_players(ctx.base)
      Valimc.TestScope.stop_neighbourhood(far)
    end)

    {:ok, there} = Valimc.TestWorld.owner(far)
    :ok = Valimc.TestScope.simulate(there, far)
    refute elem(there, 0) == elem(elem(Valimc.TestWorld.owner(ctx.key), 1), 0)

    {x, z} = {(rx + 2) * 128 + 20.5, rz * 128 + 20.5}
    source = %{Source.rcon() | dimension: :overworld, position: {x, 64.0, z}}

    Valimc.Commands.run(
      source,
      "fill #{floor(x) - 2} 63 #{floor(z) - 2} #{floor(x) + 2} 63 #{floor(z) + 2} stone"
    )

    Source.collect(source)

    me = TestPlayer.state(pid).player

    pearl = %{
      Projectile.new("minecraft:ender_pearl", %{uuid: ctx.uuid, id: me.entity_id, player: true})
      | velocity: {0.0, -0.5, 0.0}
    }

    :ok = Region.drop_items(there, [Store.body_record(pearl, <<7::128>>, {x, 66.0, z})])

    Valimc.TestWait.until(fn ->
      player = TestPlayer.state(pid).player
      abs(player.x - x) < 1.0 and abs(player.z - z) < 1.0
    end)

    Valimc.TestWait.until(fn -> TestPlayer.living(pid).health.value == 15.0 end)
    # The group of the section it landed in hosts the player now.
    # The group owning the section it landed in hosts the player (the groups
    # may since have merged, the player's view now reaching both).
    Valimc.TestWait.until(fn ->
      {:ok, {group, _}} = Valimc.TestWorld.owner(far)
      Valimc.Player.Storage.host(ctx.uuid) == group
    end)
  end
end
