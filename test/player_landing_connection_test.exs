defmodule Valimc.PlayerLandingConnectionTest do
  use ExUnit.Case, async: false
  import Valimc.TestPlayer, only: [living: 1]
  alias Valimc.Living.{Freezing, Health}
  @moduletag :tcp

  alias Valimc.Menus.Inventory
  alias Valimc.Player.{Motion, PlayerList}
  alias Valimc.Player.State, as: PlayerState

  alias Valimc.Protocol.{CombatPackets, Data, ItemStack, Particles, Wire}
  alias Valimc.TestClient, as: Client

  setup do
    nonce = System.unique_integer([:positive])
    name = "Land#{nonce}"
    uuid = Valimc.Data.UUID.offline(name)
    base = Path.join(System.tmp_dir!(), "valimc-landing-#{nonce}")
    old = Valimc.config(:world_path)
    Application.put_env(:valimc, :world_path, base)
    key = {62_000 + rem(nonce, 3_333) * 3, 980}
    {rx, rz} = key
    pose = %{x: rx * 128 + 40.5, y: 72.0, z: rz * 128 + 40.5, yaw: 0.0, pitch: 0.0}

    on_exit(fn ->
      for p <- PlayerList.all(),
          p.name == name,
          do: DynamicSupervisor.terminate_child(Valimc.ConnectionSupervisor, p.pid)

      for {pid, _} <- Valimc.TestWorld.registered(key),
          do: DynamicSupervisor.terminate_child(Valimc.RegionSupervisor, pid)

      Application.put_env(:valimc, :world_path, old)
      Valimc.TestScope.stop_neighbourhood(key, spawn: true)
      Valimc.TestScope.stop_players(base)
      File.rm_rf!(base)
    end)

    %{
      name: name,
      uuid: uuid,
      base: base,
      key: key,
      pose: pose,
      path: Valimc.Player.Storage.path(base, uuid)
    }
  end

  defp state(pid), do: Valimc.TestConn.state(pid)

  defp wait(fun, _budget \\ nil), do: Valimc.TestWait.until(fun)

  defp seed(ctx, opts) do
    mode = Keyword.get(opts, :mode, :survival)

    player =
      Map.merge(ctx.pose, %{
        living: %Valimc.Living{
          health: %Health{value: Keyword.get(opts, :health, 20.0)},
          freezing: %Freezing{},
          effects: Keyword.get(opts, :effects, %{})
        },
        y: Keyword.get(opts, :y, ctx.pose.y),
        motion: %Motion{fall_distance: Keyword.get(opts, :distance, 0.0)},
        game_mode: Valimc.Player.GameMode.new(mode),
        abilities: Valimc.Player.Abilities.for_mode(mode),
        last_death: nil
      })

    inventory = Keyword.get(opts, :inventory, %Inventory{})
    {:ok, bytes} = PlayerState.encode(ctx.uuid, PlayerState.capture(player, inventory))
    File.mkdir_p!(Path.dirname(ctx.path))
    File.write!(ctx.path, bytes)
  end

  defp login(ctx) do
    {_, client} = Client.login(ctx.name)
    client = Client.load_world(client)
    pid = Enum.find(PlayerList.all(), &(&1.name == ctx.name)).pid
    Client.send_packet(client, :play, "player_loaded", <<>>)

    wait(fn ->
      not state(pid).teleport_pending and Valimc.Player.Input.loaded?(state(pid).player.input)
    end)

    on_exit(fn -> Client.close(client) end)
    {client, pid}
  end

  defp move(client, pid, target, flags) do
    p = state(pid).player

    Client.send_raw(client, [
      Wire.frame(
        Data.id(:play, :serverbound, "move_player_pos"),
        <<p.x::float-64, target::float-64, p.z::float-64, flags>>,
        client.threshold
      ),
      Wire.frame(Data.id(:play, :serverbound, "client_tick_end"), <<>>, client.threshold)
    ])
  end

  defp fall(client, pid, bottom) do
    p = state(pid).player
    target = max(bottom, p.y - 2.0)
    move(client, pid, target, if(target == bottom, do: 1, else: 0))

    wait(fn -> state(pid).player.y == target end)

    if target != bottom, do: fall(client, pid, bottom)
    :ok
  end

  test "accepted eight-block fall applies 5 damage once and retains it on reconnect",
       ctx do
    seed(ctx,
      y: 72.0,
      inventory: %Inventory{slots: %{36 => ItemStack.new("stone", 7)}}
    )

    {client, pid} = login(ctx)
    fall(client, pid, 64.0)
    assert living(pid).health.value == 15.0
    assert state(pid).player.motion.fall_distance == 0.0

    {body, client} = Client.await(client, :play, "damage_event")
    {entity, body} = Wire.take_varint(body)
    {source, <<0, 0, 0>>} = Wire.take_varint(body)
    assert entity == state(pid).player.entity_id
    assert source == Data.registry_id("minecraft:damage_type", "minecraft:fall")
    {<<health::float-32, _::binary>>, client} = Client.await(client, :play, "set_health")
    assert health == 15.0

    Client.send_packet(client, :play, "move_player_status_only", <<1>>)
    Client.send_packet(client, :play, "chat_command", Wire.string("stats"))
    {_, client} = Client.await_stats(client)
    assert living(pid).health.value == 15.0
    Client.close(client)
    wait(fn -> Registry.lookup(Valimc.PlayerRegistry, ctx.uuid) == [] end)
    {:ok, saved} = PlayerState.decode(File.read!(ctx.path), ctx.uuid)
    assert saved.health.value == 15.0
    {second, owner} = login(ctx)
    assert living(owner).health.value == saved.health.value
    assert Enum.at(second.inventory.items, 36) == ItemStack.new("stone", 7)
  end

  # `LivingEntity.checkFallDamage` and `Player.playSound` (VMC-042d).
  test "a landing raises dust for everybody near and sounds for the others", ctx do
    seed(ctx, y: 72.0)
    {client, pid} = login(ctx)
    name = "Near" <> binary_part(ctx.name, 4, byte_size(ctx.name) - 4)
    uuid = Valimc.Data.UUID.offline(name)
    near = %{ctx | name: name, uuid: uuid, path: Valimc.Player.Storage.path(ctx.base, uuid)}
    near = %{near | pose: %{ctx.pose | x: ctx.pose.x + 3.0}}
    seed(near, y: 64.0)
    {watcher, other} = login(near)
    on_exit(fn -> DynamicSupervisor.terminate_child(Valimc.ConnectionSupervisor, other) end)
    fall(client, pid, 64.0)

    # Six blocks before its last move: three more than are safe.
    {x, z} = {ctx.pose.x, ctx.pose.z}
    ground = Valimc.TestBlocks.get({floor(x), 63, floor(z)})
    still = {0.0, 0.0, 0.0}
    dust = Particles.block("minecraft:block", ground, {x, 64.0, z}, still, 0.15, 60)

    {own, _} = until_health(client, [])
    assert payload(dust) in for({"level_particles", body} <- own, do: body)

    refute Enum.any?(own, &match?({"sound", _}, &1))

    {body, watcher} = Client.await(watcher, :play, "level_particles")
    assert body == payload(dust)
    # The fall's own sound, then its block's, half as loud and lower.
    {sound, volume, pitch} = Valimc.Data.AiFacts.fall_sound(ground)
    at = {x, 64.0, z}
    {body, watcher} = Client.await(watcher, :play, "sound")
    assert unseeded(body) == sound("minecraft:entity.player.big_fall", at, 1.0, 1.0)
    {body, _} = Client.await(watcher, :play, "sound")
    assert unseeded(body) == sound(sound, at, volume * 0.5, pitch * 0.75)
  end

  # Everything up to the packet of the hurt player's health.
  defp until_health(client, seen) do
    {id, body, client} = Client.read(client)

    case Data.name(:play, :clientbound, id) do
      "set_health" -> {seen, client}
      name -> until_health(Client.auto_reply(client, :play, name, body), [{name, body} | seen])
    end
  end

  defp payload({_id, payload}), do: IO.iodata_to_binary(payload)

  defp sound(sound, at, volume, pitch),
    do: unseeded(payload(CombatPackets.sound(sound, "player", at, volume, pitch, 0)))

  defp unseeded(body), do: binary_part(body, 0, byte_size(body) - 8)

  # Another player's steps and strokes (VMC-042d, `Player.playStepSound`).
  test "the one beside a walking player hears its steps, the walker itself does not", ctx do
    z = floor(ctx.pose.z)
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    seed(ctx, y: 64.0)
    near = %{ctx | name: ctx.name <> "b", uuid: Valimc.Data.UUID.offline(ctx.name <> "b")}
    near = %{near | path: Valimc.Player.Storage.path(ctx.base, near.uuid)}
    seed(%{near | pose: %{ctx.pose | z: ctx.pose.z + 3.0}}, y: 64.0)
    {client, pid} = login(ctx)
    {watcher, other} = login(near)
    on_exit(fn -> DynamicSupervisor.terminate_child(Valimc.ConnectionSupervisor, other) end)
    wait(fn -> state(pid).player.motion.settled end)

    # Sneaking on the ground counts no way: the first step comes 7 moves later.
    sneak(client, pid, 2)
    walk(client, pid, 8, 1)
    sneak(client, pid, 0)
    x0 = state(pid).player.x
    walk(client, pid, 14, 1)
    ground = Valimc.TestBlocks.get({floor(x0), 63, z})
    [{sound, volume, pitch}] = Valimc.Player.Steps.sounds({ground, 0}, nil)
    {heard, watcher} = sounds(watcher)

    assert Enum.map(heard, &unseeded/1) ==
             for(dx <- [1.75, 3.5], do: sound(sound, {x0 + dx, 64.0, ctx.pose.z}, volume, pitch))

    pool = for dx <- 2..7, dy <- 64..65, dz <- -1..1, do: {floor(x0) + dx, dy, z + dz}
    {:ok, observed} = Valimc.World.Region.observe_blocks(owner, pool)
    water = Valimc.Data.Blocks.default_state("water")
    {:ok, _} = Valimc.World.Region.set_blocks(owner, observed.fence, Map.new(pool, &{&1, water}))

    # It splashes into the water, and there each step is a stroke and the
    # ground's step, muffled.
    walk(client, pid, 7, 1)
    {heard, watcher} = sounds(watcher)
    [{^sound, soft, deep}] = Valimc.Player.Steps.sounds({ground, 0}, 0.0)
    at = {x0 + 5.0, 64.0, ctx.pose.z}
    assert [splash, stroke, step] = heard
    assert unseeded(step) == sound(sound, at, soft, deep)
    # How a splash and a stroke are pitched is drawn, and they are as loud as it is fast.
    assert placed(unseeded(stroke)) == placed(sound("minecraft:entity.player.swim", at, 0.0, 1.0))

    # Where the water found it, or a move on when that came before the tick.
    assert placed(unseeded(splash)) in for(
             dx <- [3.5, 3.75],
             edge = {x0 + dx, 64.0, ctx.pose.z},
             do: placed(sound("minecraft:entity.player.splash", edge, 0.0, 1.0))
           )

    # In the water it splashes no more.
    walk(client, pid, 2, 1)
    assert {[], watcher} = sounds(watcher)

    {own, _client} = sounds(client)
    assert own == []

    # Nobody within 16 blocks: nothing is made of it.
    refute PlayerList.near?(state(pid).player, pid, 1.0)
    assert PlayerList.near?(state(pid).player, pid, 16.0)
    Client.close(watcher)
    wait(fn -> not PlayerList.near?(state(pid).player, pid, 16.0) end)
  end

  # A sound but for how loud and high it is.
  defp placed(body), do: binary_part(body, 0, byte_size(body) - 8)

  # `moves` ticks of a quarter block along x.
  defp walk(client, pid, moves, flags) do
    for _ <- 1..moves, reduce: nil do
      _ ->
        p = state(pid).player

        Client.send_raw(client, [
          Wire.frame(
            Data.id(:play, :serverbound, "move_player_pos"),
            <<p.x + 0.25::float-64, p.y::float-64, p.z::float-64, flags>>,
            client.threshold
          ),
          Wire.frame(Data.id(:play, :serverbound, "client_tick_end"), <<>>, client.threshold)
        ])

        wait(fn -> state(pid).player.x == p.x + 0.25 end)
    end
  end

  # Shift held (its shared flag, 2) or let go.
  defp sneak(client, pid, flag) do
    Client.send_packet(client, :play, "player_input", <<flag * 16>>)
    wait(fn -> Bitwise.band(state(pid).player.input.shared_flags, 2) == flag end)
  end

  # What is heard up to now.
  defp sounds(client, seen \\ nil) do
    client =
      if seen, do: client, else: Client.send_packet(client, :play, "ping_request", <<7::64>>)

    {id, body, client} = Client.read(client)

    case Data.name(:play, :clientbound, id) do
      "pong_response" -> {Enum.reverse(seen || []), client}
      "sound" -> sounds(client, [body | seen || []])
      name -> sounds(Client.auto_reply(client, :play, name, body), seen || [])
    end
  end

  test "a fall past a ladder between two reports starts over (VMC-060b1)", ctx do
    seed(ctx, y: 72.0)
    {client, pid} = login(ctx)
    at = {floor(ctx.pose.x), 67, floor(ctx.pose.z)}
    :ok = Valimc.TestBlocks.set(at, Valimc.Data.Blocks.default_state("ladder"))
    fall(client, pid, 64.0)
    Client.send_packet(client, :play, "chat_command", Wire.string("stats"))
    {_, _} = Client.await_stats(client)
    # The move past it and the last one: four blocks of the eight.
    assert living(pid).health.value == 19.0
  end

  test "a ground-only report is sampled once instead of silently erasing saved fall distance",
       ctx do
    seed(ctx, y: 64.0, distance: 4.0)
    {client, pid} = login(ctx)
    Client.send_packet(client, :play, "move_player_status_only", <<1>>)
    wait(fn -> living(pid).health.value == 19.0 end)
    Client.send_packet(client, :play, "move_player_status_only", <<1>>)
    Client.send_packet(client, :play, "chat_command", Wire.string("stats"))
    {_, _} = Client.await_stats(client)
    assert state(pid).player.motion.fall_distance == 0.0
    assert living(pid).health.value == 19.0
  end

  # `ShelfMushroomBlock.bounceOn` (VMC-097a).
  test "a player that bounces on a shelf mushroom hears it", ctx do
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    {x, z} = {floor(ctx.pose.x), floor(ctx.pose.z)}
    block = &Valimc.Data.Blocks.default_state/1
    # It faces north, held by the stone south of it.
    edits = %{{x, 64, z} => block.("shelf_mushroom"), {x, 64, z + 1} => block.("stone")}
    {:ok, observed} = Valimc.World.Region.observe_blocks(owner, Map.keys(edits))
    {:ok, _} = Valimc.World.Region.set_blocks(owner, observed.fence, edits)

    seed(ctx, y: 67.0)
    {client, pid} = login(ctx)
    assert :ok = Valimc.TestConn.set_velocity(pid, {0.0, -3.0, 0.0})
    {body, _client} = Client.await(client, :play, "sound")
    at = {x + 0.5, 64.5, z + 0.5}
    chime = CombatPackets.sound("minecraft:block.shelf_mushroom.bounce", "block", at, 1.0, 1.0, 0)
    assert unseeded(body) == unseeded(payload(chime))
  end

  test "scratch collision cannot cause damage; rejected geometry cannot apply a landing",
       ctx do
    seed(ctx, y: 65.0, distance: 8.0)
    {client, pid} = login(ctx)
    assert :ok = Valimc.TestConn.set_velocity(pid, {0.0, -2.0, 0.0})
    wait(fn -> state(pid).player.motion.physical_ground end)
    assert living(pid).health.value == 20.0 and state(pid).player.y == 65.0
    move(client, pid, 63.0, 1)
    {body, client} = Client.await(client, :play, "player_position")
    _client = Client.auto_reply(client, :play, "player_position", body)
    wait(fn -> not state(pid).teleport_pending end)

    assert living(pid).health.value == 20.0 and
             state(pid).player.motion.fall_distance == 8.0
  end

  test "a fall onto farmland tramples it to dirt and lifts the player onto it", ctx do
    {x, z} = {floor(ctx.pose.x), floor(ctx.pose.z)}
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    {:ok, observed} = Valimc.World.Region.observe_blocks(owner, [{x, 63, z}])

    {:ok, _} =
      Valimc.World.Region.set_blocks(owner, observed.fence, %{
        {x, 63, z} => Valimc.Data.Blocks.default_state("farmland")
      })

    seed(ctx, y: 72.0)
    {client, pid} = login(ctx)
    # Falling to just above it, then the landing (which lifts the player).
    move(client, pid, 66.0, 0)
    wait(fn -> state(pid).player.y == 66.0 end)
    move(client, pid, 63.9375, 1)

    wait(fn ->
      Valimc.Data.Blocks.name(Valimc.Data.Blocks.block_id(Valimc.TestBlocks.get({x, 63, z}))) ==
        "dirt" and state(pid).player.y == 64.0
    end)
  end

  test "brittle ice cracks under a player that stands on it, and breaks", ctx do
    {x, z} = {floor(ctx.pose.x), floor(ctx.pose.z)}
    ice = &Valimc.Data.Blocks.state("brittle_ice", %{"age" => &1})
    :ok = Valimc.TestBlocks.set({x, 63, z}, ice.("0"))
    seed(ctx, y: 64.0)
    {client, pid} = login(ctx)

    stood = fn states ->
      wait(fn ->
        move(client, pid, 64.0, 1)
        Valimc.TestBlocks.get({x, 63, z}) in states
      end)
    end

    stood.([ice.("1")])
    # It melts away in the end, with what a broken block tells.
    stood.([0])
  end
end
