defmodule Valimc.ProjectileTravelConnectionTest do
  @moduledoc """
  Thrown things in portals, and pearls that belong to their player (VMC-097h):
  an arrow and a pearl through a gateway, a pearl that takes its player to the
  Nether, one that flies on past the loaded chunks, leaves with its player and
  comes back with it, and one that goes with a death.
  """
  use ExUnit.Case, async: false
  @moduletag :tcp
  @moduletag timeout: 240_000

  alias Valimc.Blocks.PortalBlocks
  alias Valimc.Entity.{Projectile, Store}
  alias Valimc.Menus.Inventory
  alias Valimc.Player.Food
  alias Valimc.TestPlayer
  alias Valimc.World.{Dimension, GameRules, Region}
  alias Valimc.World.Portal.Access
  import Valimc.TestWait, only: [until: 1]

  @stone Valimc.Data.Blocks.default_state("stone")

  setup do
    ctx = TestPlayer.scope("Travel", {161_001, 1993}, survival: {0, false}, cleanup_radius: 3)
    {rx, rz} = ctx.key
    nether = {Integer.floor_div(rx, 8), Integer.floor_div(rz, 8)}
    keys = Valimc.TestScope.neighborhood(ctx.key, 3) ++ Valimc.TestScope.neighborhood(nether)
    Valimc.TestScope.isolate(keys, item_simulation: true)
    on_exit(&Valimc.TestScope.stop_dimensions/0)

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
      yaw: 0.0,
      pitch: 0.0,
      game_mode: Valimc.Player.GameMode.new(:survival),
      abilities: Valimc.Player.Abilities.for_mode(:survival),
      motion: %Valimc.Player.Motion{},
      last_death: nil,
      food: %Food{}
    }

    TestPlayer.save(ctx, player, %Inventory{slots: %{}})
    ctx
  end

  defp commit(edits), do: :ok = Access.commit(Map.to_list(edits))

  defp shoot(ctx, pid, type, uuid, position, velocity, fields \\ %{}) do
    me = TestPlayer.state(pid).player
    body = Projectile.new(type, %{uuid: ctx.uuid, id: me.entity_id, player: true})
    body = Map.merge(%{body | velocity: velocity}, fields)
    {x, _, z} = position
    chunk = Valimc.Data.Grid.chunk_key(x, z)
    {:ok, owner} = Valimc.TestWorld.owner(Valimc.Data.Grid.region_key(chunk))
    :ok = Region.drop_items(owner, [Store.body_record(body, uuid, position)])
  end

  # Where the entity is now, in whichever section of the overworld around the test.
  defp find(ctx, uuid) do
    Enum.find_value(Valimc.TestScope.neighborhood(ctx.key, 3), fn key ->
      with [_ | _] <- Valimc.TestWorld.registered(key),
           {:ok, owner} <- Valimc.TestWorld.owner(key),
           %{entities: %{store: store}} <- Valimc.TestRegion.section(owner),
           {:ok, {_, id, _}} <- Store.find(store, uuid) do
        store.entries[id]
      else
        _ -> nil
      end
    end)
  end

  test "an arrow and a pearl go through a gateway, and the pearl brings its player", ctx do
    {_client, pid} = TestPlayer.login(ctx)
    {x, z} = {floor(ctx.pose.x), floor(ctx.pose.z)}
    {gate, exit} = {{x + 10, 66, z}, {x + 50, 100, z}}

    commit(for dx <- -2..12, dz <- -2..2, into: %{}, do: {{x + 50 + dx, 99, z + dz}, @stone})
    commit(%{gate => Valimc.Data.Blocks.default_state("end_gateway")})
    {:ok, entry} = Valimc.Worldgen.FullChunk.gateway_entry(gate, {exit, true})
    :ok = Access.put_block_entities(%{gate => entry})

    from = {x + 6.5, 66.4, z + 0.5}
    shoot(ctx, pid, "minecraft:arrow", <<1::128>>, from, {1.5, 0.0, 0.0})

    # It flew on out of the exit, into the floor.
    arrow =
      until(fn ->
        entry = find(ctx, <<1::128>>)
        if entry && entry.body.data.in_ground, do: entry
      end)

    assert_in_delta arrow.entity.x, x + 51, 0.6
    assert_in_delta arrow.entity.y, 100, 0.2

    # A gateway that leads nowhere lets an arrow fly on, into the wall behind it.
    blind = {x + 10, 66, z + 4}
    wall = for dy <- -2..2, dz <- -1..1, into: %{}, do: {{x + 16, 66 + dy, z + 4 + dz}, @stone}
    commit(Map.put(wall, blind, Valimc.Data.Blocks.default_state("end_gateway")))
    past = {x + 6.5, 66.4, z + 4.5}
    shoot(ctx, pid, "minecraft:arrow", <<5::128>>, past, {1.5, 0.0, 0.0})

    until(fn ->
      entry = find(ctx, <<5::128>>)
      entry && entry.body.data.in_ground && abs(entry.entity.x - x - 16) < 0.1
    end)

    # A pearl comes out at rest, and falls where it is.
    shoot(ctx, pid, "minecraft:ender_pearl", <<2::128>>, from, {1.5, 0.0, 0.0})
    until(fn -> TestPlayer.state(pid).player.x > x + 40 end)
    player = TestPlayer.state(pid).player
    assert_in_delta player.x, x + 50.5, 0.01
    assert_in_delta player.y, 100.0, 1.0
    assert TestPlayer.living(pid).health.value == 15.0
  end

  test "a pearl in a nether portal takes its player along", ctx do
    {_client, pid} = TestPlayer.login(ctx)
    {x, z} = {floor(ctx.pose.x) + 6, floor(ctx.pose.z)}

    frame =
      for dx <- -1..2, dy <- -1..3, into: %{} do
        inside = dx in 0..1 and dy in 0..2

        {{x + dx, 65 + dy, z},
         if(inside, do: PortalBlocks.portal(:x), else: PortalBlocks.obsidian())}
      end

    commit(frame)

    # Ground around where the way out may be.
    Dimension.within(:the_nether, fn ->
      {nx, nz} = {floor(x / 8), floor(z / 8)}

      for px <- (nx - 3)..(nx + 4), pz <- (nz - 3)..(nz + 3), py <- 63..70 do
        {{px, py, pz}, if(py == 63, do: PortalBlocks.obsidian(), else: 0)}
      end
      |> Enum.chunk_every(128)
      |> Enum.each(&commit(Map.new(&1)))
    end)

    from = {x + 1.0, 66.0, z - 3.5}
    shoot(ctx, pid, "minecraft:ender_pearl", <<3::128>>, from, {0.0, 0.0, 1.0})
    until(fn -> TestPlayer.state(pid).player.dimension == :the_nether end)
    player = until(fn -> TestPlayer.state(pid).player end)
    assert abs(player.x - x / 8) < 20 and abs(player.z - z / 8) < 20
    assert TestPlayer.living(pid).health.value == 15.0
  end

  test "a pearl flies on by itself, leaves with its player and comes back with it", ctx do
    {client, pid} = TestPlayer.login(ctx)
    start = {ctx.pose.x + 20, 200.0, ctx.pose.z}
    weightless = %{no_gravity: true}
    pearl = <<4::128>>
    shoot(ctx, pid, "minecraft:ender_pearl", pearl, start, {3.0, 0.0, 0.0}, weightless)

    # Far past what the player's view holds loaded, in another section.
    until(fn ->
      entry = find(ctx, pearl)
      entry && entry.entity.x > ctx.pose.x + 150
    end)

    until(fn -> is_map_key(TestPlayer.state(pid).player.pearls, pearl) end)
    Valimc.TestClient.close(client)
    until(fn -> Registry.lookup(Valimc.PlayerRegistry, ctx.uuid) == [] end)
    until(fn -> find(ctx, pearl) == nil end)
    {:ok, bytes} = File.read(ctx.path)
    {:ok, saved} = Valimc.Player.State.decode(bytes, ctx.uuid)
    assert %{^pearl => {:overworld, %{x: left}}} = saved.pearls
    assert left > ctx.pose.x + 120

    {_client, pid} = TestPlayer.login(ctx)
    TestPlayer.tick(pid)
    back = until(fn -> find(ctx, pearl) end)
    assert back.entity.x >= left and back.body.no_gravity
    until(fn -> find(ctx, pearl).entity.x > left + 20 end)

    # A death takes it, as the game rule says; it stays when the rule is off.
    on_exit(fn -> GameRules.set(:ender_pearls_vanish_on_death, true) end)
    GameRules.set(:ender_pearls_vanish_on_death, false)
    fallen = &%{&1 | health: %{&1.health | value: 0.0}}
    TestPlayer.put_living(pid, fallen)
    Valimc.Player.PlayerList.update(pid, TestPlayer.state(pid).player)
    at = find(ctx, pearl).entity.x
    until(fn -> find(ctx, pearl).entity.x > at end)
    GameRules.set(:ender_pearls_vanish_on_death, true)
    until(fn -> find(ctx, pearl) == nil end)
    until(fn -> TestPlayer.state(pid).player.pearls == %{} end)
  end
end
