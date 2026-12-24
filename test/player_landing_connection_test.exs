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
end
