defmodule Valimc.PlayerPlacementConnectionTest do
  use ExUnit.Case, async: false
  @moduletag :tcp
  alias Valimc.Player.{GameMode, PlayerList}
  alias Valimc.Menus.Inventory
  alias Valimc.Player.State, as: PlayerState
  alias Valimc.Protocol.{ItemStack, Wire}
  alias Valimc.TestClient, as: Client

  setup do
    nonce = System.unique_integer([:positive])
    base = Path.join(System.tmp_dir!(), "valimc-live-place-#{nonce}")
    previous = Valimc.config(:world_path)
    Application.put_env(:valimc, :world_path, base)
    key = {70_000 + rem(nonce, 3_333) * 3, 1800}
    {rx, rz} = key
    span = Valimc.Data.Grid.region_size() * 16
    pose = %{x: rx * span + 40.5, y: 64.0, z: rz * span + 40.5, yaw: 0.0, pitch: 0.0}
    name = "Place#{nonce}"
    uuid = Valimc.Data.UUID.offline(name)

    on_exit(fn ->
      for player <- PlayerList.all(),
          player.name == name,
          do: DynamicSupervisor.terminate_child(Valimc.ConnectionSupervisor, player.pid)

      for x <- (rx - 1)..(rx + 1),
          z <- (rz - 1)..(rz + 1),
          {pid, _} <- Valimc.TestWorld.registered({x, z}),
          do: DynamicSupervisor.terminate_child(Valimc.RegionSupervisor, pid)

      Application.put_env(:valimc, :world_path, previous)
      Valimc.TestScope.stop_players(base)
      File.rm_rf!(base)
    end)

    %{
      base: base,
      key: key,
      pose: pose,
      name: name,
      uuid: uuid,
      target: {floor(pose.x), 64, floor(pose.z) + 3}
    }
  end

  defp seed(c, mode, slots \\ %{}) do
    player =
      Map.merge(c.pose, %{
        game_mode: GameMode.new(mode),
        abilities: Valimc.Player.Abilities.for_mode(mode)
      })

    inventory = %Inventory{
      slots:
        Map.merge(
          %{
            36 => ItemStack.new("stone", 7),
            37 => ItemStack.new("oak_slab", 9),
            45 => ItemStack.new("oak_slab", 11)
          },
          slots
        )
    }

    {:ok, bytes} = PlayerState.encode(c.uuid, PlayerState.capture(player, inventory))
    path = Valimc.Player.Storage.path(c.base, c.uuid)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, bytes)
    :ok = Valimc.TestBlocks.set(c.target, 0)
  end

  defp login(c, loaded \\ true) do
    {_, client} = Client.login(c.name)
    client = Client.load_world(client)
    if loaded, do: Client.send_packet(client, :play, "player_loaded", <<>>)
    pid = Enum.find(PlayerList.all(), &(&1.name == c.name)).pid
    on_exit(fn -> Client.close(client) end)
    {client, pid}
  end

  defp send_place(client, position, face \\ 1, y \\ 0.5, hand \\ 0, seq \\ 1) do
    Client.send_packet(client, :play, "use_item_on", [
      Wire.varint(hand),
      Wire.position(position),
      Wire.varint(face),
      <<0.5::float-32, y::float-32, 0.5::float-32, 0, 0>>,
      Wire.varint(seq)
    ])
  end

  defp ack(client, seq \\ 1) do
    {bytes, client} = Client.await(client, :play, "block_changed_ack")
    assert {seq, <<>>} == Wire.take_varint(bytes)
    client
  end

  defp wait(fun, _budget \\ nil), do: Valimc.TestWait.until(fun)

  test "survival chest placement consumes either hand, owns an immediately usable menu and survives login",
       c do
    c = %{c | pose: %{c.pose | yaw: 90.0}}
    seed(c, :survival, %{36 => ItemStack.new("chest", 2), 45 => ItemStack.new("chest", 3)})
    {client, pid} = login(c)
    send_place(client, c.target)
    client = ack(client)
    dry = Valimc.Data.Blocks.state("chest", %{"facing" => "east"})
    assert Valimc.TestBlocks.get(c.target) == dry
    assert Valimc.TestConn.state(pid).inventory.slots[36] == ItemStack.new("chest")
    {x, y, z} = c.target
    wet = {x - 2, y, z}
    :ok = Valimc.TestBlocks.set(wet, 89)
    send_place(client, wet, 1, 0.5, 1, 2)
    client = ack(client, 2)
    wet_state = Valimc.Data.Blocks.state("chest", %{"facing" => "east", "waterlogged" => "true"})
    assert Valimc.TestBlocks.get(wet) == wet_state
    assert Valimc.TestConn.state(pid).inventory.slots[45] == ItemStack.new("chest", 2)

    # The same facing on its clockwise side joins and spends the last chest.
    partner = {x, y, z + 1}
    :ok = Valimc.TestBlocks.set(partner, 0)
    send_place(client, partner, 1, 0.5, 0, 3)
    client = ack(client, 3)

    assert Valimc.Blocks.Chest.connected_position(Valimc.TestBlocks.get(c.target), c.target) ==
             partner

    assert Valimc.Blocks.Chest.connected_position(Valimc.TestBlocks.get(partner), partner) ==
             c.target

    assert Valimc.TestConn.state(pid).inventory.slots[36] == nil

    send_place(client, c.target, 1, 0.5, 0, 4)
    client = ack(client, 4)
    {_body, client} = Client.await(client, :play, "open_screen")
    assert Valimc.TestConn.state(pid).table_menu.position == c.target
    assert Valimc.TestConn.state(pid).table_menu.view.rows == 6
    assert tuple_size(Valimc.TestConn.state(pid).table_menu.view.slots) == 54
    Client.close(client)

    wait(fn ->
      not Process.alive?(pid) and Registry.lookup(Valimc.PlayerRegistry, c.uuid) == []
    end)

    {_fresh, fresh_pid} = login(c)
    assert Valimc.TestConn.state(fresh_pid).inventory.slots[36] == nil
    assert Valimc.TestConn.state(fresh_pid).inventory.slots[45] == ItemStack.new("chest", 2)
    {:ok, owner} = Valimc.TestWorld.existing_owner(c.key)
    containers = Valimc.TestRegion.section(owner).containers
    assert containers.sequence == 3
    assert containers.entries[c.target].slots == Tuple.duplicate(nil, 27)
    assert containers.entries[partner].slots == Tuple.duplicate(nil, 27)
    assert containers.entries[wet].slots == Tuple.duplicate(nil, 27)
    assert Valimc.TestWorld.item_snapshot(c.key) == %{}
  end

  test "a placed enchanting table opens", c do
    seed(c, :survival, %{36 => ItemStack.new("enchanting_table")})
    {client, pid} = login(c)
    send_place(client, c.target)
    client = ack(client)

    assert Valimc.TestBlocks.get(c.target) ==
             Valimc.Data.Blocks.default_state("enchanting_table")

    assert Valimc.TestConn.state(pid).inventory.slots[36] == nil
    send_place(client, c.target, 1, 0.5, 0, 2)
    {_, _client} = Client.await(client, :play, "open_screen")
    assert Valimc.TestConn.state(pid).table_menu.kind == :enchanting
  end

  test "a chest an anvil renamed places with its name", c do
    chest = ItemStack.new("chest")
    %{result: named} = Valimc.Menus.Anvil.result(chest, nil, "Supplies", false)
    seed(c, :survival, %{36 => named})
    {client, _} = login(c)
    send_place(client, c.target)
    _client = ack(client)
    {:ok, owner} = Valimc.TestWorld.existing_owner(c.key)

    assert Valimc.TestRegion.section(owner).containers.entries[c.target].name ==
             ItemStack.component(named, "minecraft:custom_name")
  end

  test "using an empty hand does nothing", c do
    seed(c, :survival)
    {client, pid} = login(c)
    Client.send_packet(client, :play, "set_carried_item", <<5::16>>)

    Client.send_packet(client, :play, "use_item", [
      Wire.varint(0),
      Wire.varint(1),
      <<0.0::float-32, 0.0::float-32>>
    ])

    _client = ack(client)
    assert Process.alive?(pid)
  end

  test "a chest beside a chest that would not join it places single, as vanilla's", c do
    c = %{c | pose: %{c.pose | yaw: 90.0}}
    seed(c, :survival, %{36 => ItemStack.new("chest", 3)})
    {x, y, z} = c.target
    for position <- [{x, y, z + 1}, {x + 1, y, z}], do: :ok = Valimc.TestBlocks.set(position, 0)
    {client, pid} = login(c)
    east = Valimc.Data.Blocks.state("chest", %{"facing" => "east"})
    north = Valimc.Data.Blocks.state("chest", %{"facing" => "north"})
    send_place(client, c.target)
    client = ack(client)
    assert Valimc.TestBlocks.get(c.target) == east

    # Facing another way beside it, and behind it along its facing.
    Valimc.TestConn.replace(pid, &put_in(&1.player.yaw, 0.0))
    send_place(client, {x, y, z + 1}, 1, 0.5, 0, 2)
    client = ack(client, 2)
    assert Valimc.TestBlocks.get({x, y, z + 1}) == north
    Valimc.TestConn.replace(pid, &put_in(&1.player.yaw, 90.0))
    send_place(client, {x + 1, y, z}, 1, 0.5, 0, 3)
    _client = ack(client, 3)
    assert Valimc.TestBlocks.get({x + 1, y, z}) == east
    assert Valimc.TestConn.state(pid).inventory.slots[36] == nil
  end

  test "a chest places in the columns on either side of a region line", c do
    {rx, _} = c.key
    line = (rx + 1) * Valimc.Data.Grid.region_size() * 16
    c = %{c | pose: %{c.pose | x: line - 1.5, yaw: 90.0}}
    seed(c, :survival, %{36 => ItemStack.new("chest", 2)})
    {_, _, z} = c.target
    west = {line - 1, 64, z}
    east = {line, 64, z + 2}
    for position <- [west, east], do: :ok = Valimc.TestBlocks.set(position, 0)
    {client, pid} = login(c)
    chest = Valimc.Data.Blocks.state("chest", %{"facing" => "east"})

    send_place(client, west)
    client = ack(client)
    assert Valimc.TestBlocks.get(west) == chest
    send_place(client, east, 1, 0.5, 0, 2)
    _client = ack(client, 2)
    assert Valimc.TestBlocks.get(east) == chest
    assert Valimc.TestConn.state(pid).inventory.slots[36] == nil
  end

  test "a block places against a clicked block in the neighbouring section of its group", c do
    {rx, rz} = c.key
    line = (rx + 1) * Valimc.Data.Grid.region_size() * 16
    c = %{c | pose: %{c.pose | x: line - 1.5}}
    seed(c, :survival)
    {_, _, z} = c.target
    clicked = {line - 1, 64, z}
    placed = {line, 64, z}
    :ok = Valimc.TestBlocks.set(clicked, 1)
    :ok = Valimc.TestBlocks.set(placed, 0)
    {client, pid} = login(c)

    wait(fn ->
      match?(
        {{:ok, {group, _}}, {:ok, {group, _}}},
        {Valimc.TestWorld.existing_owner({rx, rz}), Valimc.TestWorld.existing_owner({rx + 1, rz})}
      )
    end)

    send_place(client, clicked, 5)
    _client = ack(client)
    assert Valimc.TestBlocks.get(placed) == 1
    assert Valimc.TestConn.state(pid).inventory.slots[36].count == 6
  end

  test "a bed is placed over a section's border, and breaks whole", c do
    {rx, rz} = c.key
    line = (rx + 1) * Valimc.Data.Grid.region_size() * 16
    c = %{c | pose: %{c.pose | x: line - 1.5, yaw: -90.0}}
    seed(c, :creative, %{36 => ItemStack.new("red_bed")})
    {_, _, z} = c.target
    [foot, head] = [{line - 1, 64, z}, {line, 64, z}]
    for cell <- [foot, head], do: :ok = Valimc.TestBlocks.set(cell, 0)
    {client, _pid} = login(c)

    wait(fn ->
      match?(
        {{:ok, {group, _}}, {:ok, {group, _}}},
        {Valimc.TestWorld.existing_owner({rx, rz}), Valimc.TestWorld.existing_owner({rx + 1, rz})}
      )
    end)

    bed = fn part ->
      Valimc.Data.Blocks.state("red_bed", %{
        "facing" => "east",
        "part" => part,
        "occupied" => "false"
      })
    end

    send_place(client, foot)
    client = ack(client)
    wait(fn -> Valimc.TestBlocks.get(head) == bed.("head") end)
    assert Valimc.TestBlocks.get(foot) == bed.("foot")

    # Its head broken, the foot over the border goes too.
    Client.send_packet(client, :play, "player_action", [
      Wire.varint(0),
      Wire.position(head),
      <<1>>,
      Wire.varint(2)
    ])

    _client = ack(client, 2)
    wait(fn -> Valimc.TestBlocks.get(foot) == 0 end)
    assert Valimc.TestBlocks.get(head) == 0
  end

  test "a jigsaw in survival is corrected without a shell or item loss", c do
    held = %{36 => ItemStack.new("jigsaw", 3)}
    seed(c, :survival, held)
    {x, y, z} = c.target
    floor = {x, y - 1, z}
    :ok = Valimc.TestBlocks.set(floor, 1)
    {client, pid} = login(c)

    # Click the solid floor's top face, as the client did, so the item targets the air above it.
    send_place(client, floor, 1, 0.5, 0, 1)
    # The corrections precede the acknowledgement, as vanilla sends them.
    client |> corrected(c.target) |> ack(1)

    assert Valimc.TestBlocks.get(c.target) == 0
    assert Map.take(Valimc.TestConn.state(pid).inventory.slots, [36]) == held
    {:ok, owner} = Valimc.TestWorld.existing_owner(c.key)
    assert Valimc.TestRegion.section(owner).containers.entries == %{}
  end

  test "a spawner and a creaking heart begin with the record of a fresh one", c do
    seed(c, :survival, %{36 => ItemStack.new("spawner", 2), 45 => ItemStack.new("creaking_heart")})

    {x, y, z} = c.target

    for dy <- [-1, 1, 2],
        do: :ok = Valimc.TestBlocks.set({x, y + dy, z}, if(dy == -1, do: 1, else: 0))

    {client, pid} = login(c)
    client = client |> send_place({x, y - 1, z}, 1) |> ack()
    client |> send_place(c.target, 1, 0.5, 1, 2) |> ack(2)

    name = &Valimc.Data.Blocks.name(Valimc.Data.Blocks.block_id(Valimc.TestBlocks.get(&1)))
    assert name.(c.target) == "spawner"
    assert name.({x, y + 1, z}) == "creaking_heart"
    slots = Valimc.TestConn.state(pid).inventory.slots
    assert slots[36].count == 1 and slots[45] == nil
    {:ok, owner} = Valimc.TestWorld.existing_owner(c.key)

    for at <- [c.target, {x, y + 1, z}],
        do: assert(is_map_key(Valimc.TestRegion.section(owner).block_entities.entries, at))
  end

  test "a lily pad places by use on the water looked at, not by a click on a block", c do
    seed(c, :survival, %{36 => ItemStack.new("lily_pad", 2)})
    {bx, _, bz} = {floor(c.pose.x), 64, floor(c.pose.z)}
    water = {bx, 63, bz + 2}
    :ok = Valimc.TestBlocks.set(water, Valimc.Data.Blocks.default_state("water"))

    for position <- [{bx, 64, bz + 1}, {bx, 64, bz + 2}, {bx, 65, bz + 1}, {bx, 65, bz + 2}],
        do: :ok = Valimc.TestBlocks.set(position, 0)

    {client, pid} = login(c)

    # A click on the water's cell as on a block places nothing (`PlaceOnWaterBlockItem.useOn`).
    send_place(client, water, 1)
    client = ack(client)
    assert Valimc.TestBlocks.get({bx, 64, bz + 2}) == 0

    # Used looking south and down at the water two blocks ahead: the pad goes on it.
    Client.send_packet(client, :play, "use_item", [
      Wire.varint(0),
      Wire.varint(2),
      <<0.0::float-32, 41.0::float-32>>
    ])

    _client = ack(client, 2)

    wait(fn ->
      Valimc.TestBlocks.get({bx, 64, bz + 2}) == Valimc.Data.Blocks.default_state("lily_pad")
    end)

    assert Valimc.TestConn.state(pid).inventory.slots[36].count == 1
  end

  # The client's predicted block in the target air cell is reset.
  defp corrected(client, position) do
    {bytes, client} = Client.await(client, :play, "block_update")

    if bytes == IO.iodata_to_binary([Wire.position(position), Wire.varint(0)]),
      do: client,
      else: corrected(client, position)
  end

  test "survival consumes owned main/offhand stacks and persists wet/double placements across fresh login",
       c do
    seed(c, :survival)
    {client, pid} = login(c)
    send_place(client, c.target)
    client = ack(client)
    assert Valimc.TestBlocks.get(c.target) == 1
    assert Valimc.TestConn.state(pid).inventory.slots[36].count == 6
    :ok = Valimc.TestBlocks.set(c.target, 89)
    send_place(client, c.target, 1, 0.5, 1, 2)
    client = ack(client, 2)
    slab = &Valimc.Data.Blocks.state("oak_slab", %{"type" => &1, "waterlogged" => &2})
    assert Valimc.TestBlocks.get(c.target) == slab.("bottom", "true")
    assert Valimc.TestConn.state(pid).inventory.slots[45].count == 10
    send_place(client, c.target, 1, 0.5, 1, 3)
    client = ack(client, 3)
    assert Valimc.TestBlocks.get(c.target) == slab.("double", "false")
    assert Valimc.TestConn.state(pid).inventory.slots[45].count == 9
    assert Valimc.TestWorld.item_snapshot(c.key) == %{}
    Client.close(client)

    wait(fn ->
      not Process.alive?(pid) and Registry.lookup(Valimc.PlayerRegistry, c.uuid) == []
    end)

    {_fresh, fresh_pid} = login(c)
    assert Valimc.TestConn.state(fresh_pid).inventory.slots[36].count == 6
    assert Valimc.TestConn.state(fresh_pid).inventory.slots[45].count == 9
    assert Valimc.TestBlocks.get(c.target) == slab.("double", "false")
  end

  test "survival body, occupied, reach and unloaded refusals preserve source stacks and counters",
       c do
    seed(c, :survival)
    {client, pid} = login(c, false)
    before = Valimc.TestConn.state(pid).inventory.slots
    send_place(client, c.target)
    client = ack(client)
    Client.send_packet(client, :play, "player_loaded", <<>>)
    feet = {floor(c.pose.x), 64, floor(c.pose.z)}
    send_place(client, feet, 1, 0.5, 0, 2)
    client = ack(client, 2)
    assert Valimc.TestBlocks.get(feet) == 0
    {x, y, z} = c.target
    assert :ok = Valimc.TestBlocks.set(c.target, 1)
    assert :ok = Valimc.TestBlocks.set({x, y + 1, z}, 15)
    send_place(client, c.target, 1, 0.5, 0, 3)
    client = ack(client, 3)
    send_place(client, {x, y, z + 40}, 1, 0.5, 0, 4)
    _client = ack(client, 4)
    assert Valimc.TestBlocks.get({x, y + 1, z}) == 15
    assert Valimc.TestConn.state(pid).inventory.slots == before
  end

  test "a block cannot be placed into another player standing there", c do
    seed(c, :survival)
    other = "Peer#{System.unique_integer([:positive])}"
    other_uuid = Valimc.Data.UUID.offline(other)
    {tx, _, tz} = c.target

    peer =
      Map.merge(c.pose, %{
        x: tx + 0.5,
        z: tz + 0.5,
        game_mode: GameMode.new(:survival),
        abilities: Valimc.Player.Abilities.for_mode(:survival)
      })

    {:ok, bytes} = PlayerState.encode(other_uuid, PlayerState.capture(peer, %Inventory{}))
    path = Valimc.Player.Storage.path(c.base, other_uuid)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, bytes)
    {_, peer_client} = Client.login(other)
    on_exit(fn -> Client.close(peer_client) end)
    Client.load_world(peer_client)
    wait(fn -> Enum.any?(PlayerList.all(), &(&1.name == other)) end)
    {client, pid} = login(c)
    before = Valimc.TestConn.state(pid).inventory.slots
    send_place(client, c.target)
    _client = ack(client)
    assert Valimc.TestBlocks.get(c.target) == 0
    assert Valimc.TestConn.state(pid).inventory.slots == before
  end

  test "a survival hoe tills grass and wears; bone meal grows the crop and is used up", c do
    seed(c, :survival, %{36 => ItemStack.new("iron_hoe"), 37 => ItemStack.new("bone_meal", 3)})
    {x, _, z} = c.target
    grass = {x, 63, z}
    {client, pid} = login(c)
    wait(fn -> Valimc.Player.Input.loaded?(Valimc.TestConn.state(pid).player.input) end)

    send_place(client, grass)
    client = ack(client)
    farmland = Valimc.Data.Blocks.default_state("farmland")
    assert Valimc.TestBlocks.get(grass) == farmland
    hoe = Valimc.TestConn.state(pid).inventory.slots[36]
    assert hoe.item_id == Valimc.Protocol.Data.item("iron_hoe")
    assert hoe.components["minecraft:damage"] == 1

    :ok = Valimc.TestBlocks.set({x, 64, z}, Valimc.Data.Blocks.default_state("wheat"))
    Client.send_packet(client, :play, "set_carried_item", <<1::16>>)
    wait(fn -> Valimc.TestConn.state(pid).inventory.selected == 1 end)
    send_place(client, {x, 64, z}, 1, 0.5, 0, 2)
    _client = ack(client, 2)
    wheat = Valimc.TestBlocks.get({x, 64, z})
    assert {"age", age} = List.keyfind(Valimc.Data.Blocks.properties(wheat), "age", 0)
    assert String.to_integer(age) in 2..5
    assert Valimc.TestConn.state(pid).inventory.slots[37] == ItemStack.new("bone_meal", 2)
  end
end
