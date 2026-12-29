defmodule Valimc.BucketConnectionTest do
  @moduledoc """
  Buckets through a connection (VMC-031a): `use_item` casts the player's own
  ray; an empty bucket takes the source it looks at, a full one pours beside
  the block face it looks at, and lava poured beside water hardens.
  """
  use ExUnit.Case, async: false
  @moduletag :tcp

  alias Valimc.Data.Blocks, as: BlockRegistry
  alias Valimc.Menus.Inventory
  alias Valimc.Player.{Food, PlayerList}
  alias Valimc.Protocol.{ItemStack, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.World.Region
  import Valimc.TestPlayer, only: [park: 1, state: 1]

  setup do: Valimc.TestPlayer.scope("Bucket", {141_000, 991}, survival: {1, false})

  defp login(ctx) do
    {_, client} = Client.configure_session(Client.begin_login(ctx.name), ctx.name)
    Client.send_packet(client, :configuration, "finish_configuration", <<>>)
    {_, client} = Client.await(client, :play, "login")

    {pid, _} =
      Valimc.TestWait.until(fn ->
        Enum.find(:ets.tab2list(PlayerList), fn {_, p} -> p.name == ctx.name end)
      end)

    park(pid)
    client = Client.load_world(client)
    Client.send_packet(client, :play, "player_loaded", <<>>)

    Valimc.TestWait.until(fn ->
      not state(pid).teleport_pending and Valimc.Player.Input.loaded?(state(pid).player.input)
    end)

    on_exit(fn -> Client.close(client) end)
    {client, pid}
  end

  defp seed(ctx, inventory) do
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

    Valimc.TestPlayer.save(ctx, player, inventory)
  end

  # Use the held item looking straight down.
  defp use_down(client, sequence, pitch \\ 90.0) do
    Client.send_packet(
      client,
      :play,
      "use_item",
      IO.iodata_to_binary([
        Wire.varint(0),
        Wire.varint(sequence),
        <<0::float-32, pitch::float-32>>
      ])
    )

    {<<^sequence>>, client} = Client.await(client, :play, "block_changed_ack")
    client
  end

  defp set(ctx, edits) do
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    {:ok, observed} = Region.observe_blocks(owner, Map.keys(edits))
    {:ok, _} = Region.set_blocks(owner, observed.fence, edits)
  end

  defp block(position),
    do: BlockRegistry.name(BlockRegistry.block_id(Valimc.TestBlocks.get(position)))

  test "an empty bucket takes the source below; the full ones pour it back and lava hardens",
       ctx do
    seed(ctx, %Inventory{slots: %{36 => ItemStack.new("bucket")}})
    feet = {trunc(Float.floor(ctx.pose.x)), 64, trunc(Float.floor(ctx.pose.z))}
    {fx, fy, fz} = feet
    set(ctx, %{feet => BlockRegistry.default_state("water")})
    {client, pid} = login(ctx)

    client = use_down(client, 1)
    Valimc.TestWait.until(fn -> block(feet) == "air" end)
    assert state(pid).inventory.slots[36] == ItemStack.new("water_bucket")

    # Poured on the floor's top face: back into the feet cell.
    client = use_down(client, 2)
    Valimc.TestWait.until(fn -> block(feet) == "water" end)
    assert state(pid).inventory.slots[36] == ItemStack.new("bucket")

    # Lava poured where it meets the water at once makes obsidian.
    set(ctx, %{
      feet => BlockRegistry.default_state("air"),
      {fx + 1, fy, fz} => BlockRegistry.default_state("water")
    })

    Valimc.TestConn.replace(pid, fn s ->
      %{s | inventory: %{s.inventory | slots: %{36 => ItemStack.new("lava_bucket")}}}
    end)

    _client = use_down(client, 3)
    Valimc.TestWait.until(fn -> block(feet) == "obsidian" end)
    assert state(pid).inventory.slots[36] == ItemStack.new("bucket")
  end

  defp heard(client, last) do
    {body, client} = Client.await(client, :play, "sound")
    {0, rest} = Wire.take_varint(body)
    {name, _} = Wire.take_string(rest)
    if name == last, do: client, else: heard(client, last)
  end

  test "the others hear a bucket, and one a full inventory has no room for drops", ctx do
    slots = Map.new(9..45, &{&1, ItemStack.new("stone", 64)})
    seed(ctx, %Inventory{slots: Map.put(slots, 36, ItemStack.new("bucket", 2))})
    feet = {floor(ctx.pose.x), 64, floor(ctx.pose.z)}
    set(ctx, %{feet => BlockRegistry.default_state("water")})
    {client, pid} = login(ctx)

    other = Valimc.TestPlayer.scope("Hearer", {141_000, 991})
    Application.put_env(:valimc, :world_path, ctx.base)
    other = %{other | base: ctx.base, path: Valimc.Player.Storage.path(ctx.base, other.uuid)}
    Valimc.TestPlayer.save(other, %{ctx.pose | x: ctx.pose.x + 2.0}, %Inventory{})
    {watcher, _} = Valimc.TestPlayer.login(other)
    watcher = Client.await_spawn(watcher, state(pid).player.entity_id)

    client = use_down(client, 1)
    watcher = heard(watcher, "minecraft:item.bucket.fill")
    assert state(pid).inventory.slots[36] == ItemStack.new("bucket")
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)

    dropped =
      for {_, %{kind: :item, stack: stack}} <-
            Valimc.TestRegion.section(owner).entities.store.entries,
          do: stack

    assert dropped == [ItemStack.new("water_bucket")]

    Valimc.TestConn.replace(pid, fn s ->
      put_in(s.inventory.slots[36], ItemStack.new("lava_bucket"))
    end)

    use_down(client, 2)
    heard(watcher, "minecraft:item.bucket.empty_lava")
  end

  test "in the Nether water boils away with a hiss and smoke", ctx do
    on_exit(fn -> Valimc.TestScope.stop_dimensions() end)
    seed(ctx, %Inventory{slots: %{36 => ItemStack.new("water_bucket")}})
    {client, pid} = login(ctx)
    pose = Map.merge(ctx.pose, %{y: 100.0, dimension: :the_nether})
    deadline = System.monotonic_time(:millisecond) + 5000
    assert {:ok, :ok} = GenServer.call(pid, {:command_op, {:teleport, pose}, deadline}, 6000)
    {_respawn, client} = Client.await(client, :play, "respawn")
    {position, client} = Client.await(client, :play, "player_position")
    client = Client.auto_reply(client, :play, "player_position", position)
    Valimc.TestWait.until(fn -> not state(pid).teleport_pending end)
    feet = {x, y, z} = {floor(ctx.pose.x), 100, floor(ctx.pose.z)}

    Valimc.World.Dimension.within(:the_nether, fn ->
      :ok = Valimc.TestBlocks.set({x, y - 1, z}, BlockRegistry.default_state("stone"))
      for dy <- 0..1, do: :ok = Valimc.TestBlocks.set({x, y + dy, z}, 0)
    end)

    client = Client.load_world(client)
    Client.send_packet(client, :play, "player_loaded", <<>>)
    Valimc.TestWait.until(fn -> Valimc.Player.Input.loaded?(state(pid).player.input) end)
    # The user's own client plays the hiss; the smoke is for everyone.
    use = [Wire.varint(0), Wire.varint(1), <<0::float-32, 90.0::float-32>>]
    Client.send_packet(client, :play, "use_item", IO.iodata_to_binary(use))
    {_smoke, client} = Client.await(client, :play, "level_particles")
    {<<1>>, _} = Client.await(client, :play, "block_changed_ack")
    assert state(pid).inventory.slots[36] == ItemStack.new("bucket")
    assert Valimc.World.Dimension.within(:the_nether, fn -> Valimc.TestBlocks.get(feet) end) == 0
  end

  test "a boat used on water is put there, facing as the player does (VMC-046a1)", ctx do
    seed(ctx, %Inventory{slots: %{36 => ItemStack.new("oak_boat")}})
    {fx, fz} = {trunc(Float.floor(ctx.pose.x)), trunc(Float.floor(ctx.pose.z))}
    water = BlockRegistry.default_state("water")
    set(ctx, for(dx <- -1..1, dz <- 1..3, into: %{}, do: {{fx + dx, 64, fz + dz}, water}))
    {client, pid} = login(ctx)
    # Not into the player's own box, which would be in its way.
    client = use_down(client, 1)
    assert state(pid).inventory.slots[36] == ItemStack.new("oak_boat")
    _client = use_down(client, 2, 25.0)
    Valimc.TestWait.until(fn -> state(pid).inventory.slots[36] == nil end)
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    store = Valimc.TestRegion.section(owner).entities.store

    assert [yaw] =
             for({_, %{body: %{type: "minecraft:oak_boat", yaw: yaw}}} <- store.entries, do: yaw)

    assert yaw == 0.0
  end

  test "a boat's entity data says which boat it is, and none that is no boat", ctx do
    data = &%{"minecraft:entity_data" => %{"id" => &1, "data" => {:compound, %{}}}}
    pig = %{ItemStack.new("oak_boat") | components: data.("minecraft:pig")}
    raft = %{ItemStack.new("oak_boat") | components: data.("minecraft:bamboo_raft")}
    seed(ctx, %Inventory{slots: %{36 => pig, 37 => raft}})
    {fx, fz} = {trunc(Float.floor(ctx.pose.x)), trunc(Float.floor(ctx.pose.z))}
    water = BlockRegistry.default_state("water")
    set(ctx, for(dx <- -1..1, dz <- 1..3, into: %{}, do: {{fx + dx, 64, fz + dz}, water}))
    {client, pid} = login(ctx)
    client = use_down(client, 1, 25.0)
    assert state(pid).inventory.slots[36] == pig
    Client.send_packet(client, :play, "set_carried_item", <<1::16>>)
    _client = use_down(client, 2, 25.0)
    Valimc.TestWait.until(fn -> state(pid).inventory.slots[37] == nil end)
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    store = Valimc.TestRegion.section(owner).entities.store
    types = for {_, %{body: %{type: type}}} <- store.entries, do: type
    assert "minecraft:bamboo_raft" in types
    refute "minecraft:pig" in types or "minecraft:oak_boat" in types
  end

  # The M3 gate's disconnect: a pickup that takes nothing (a solid block, or
  # seagrass, which holds water but is no `BucketPickup`) left the session on
  # `{:ok, 0}`.
  test "an empty bucket on a block it cannot take from changes nothing", ctx do
    seed(ctx, %Inventory{slots: %{36 => ItemStack.new("bucket")}})
    feet = {trunc(Float.floor(ctx.pose.x)), 64, trunc(Float.floor(ctx.pose.z))}
    {fx, fy, fz} = feet
    {client, pid} = login(ctx)

    # Looking down at the floor.
    client = use_down(client, 1)
    assert Process.alive?(pid)
    assert state(pid).inventory.slots[36] == ItemStack.new("bucket")

    set(ctx, %{feet => BlockRegistry.default_state("seagrass")})
    _client = use_down(client, 2)
    assert Process.alive?(pid)
    assert block(feet) == "seagrass"
    assert block({fx, fy - 1, fz}) != "air"
    assert state(pid).inventory.slots[36] == ItemStack.new("bucket")
  end
end
