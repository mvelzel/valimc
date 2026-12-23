defmodule Valimc.MapConnectionTest do
  @moduledoc """
  A player's maps over the wire (VMC-051d1): an empty map used, the area
  drawn while the map is held, the player's mark, and what a map in the
  inventory and one put away does; a map in an item frame and a banner on one
  (VMC-051d3).
  """
  use ExUnit.Case, async: false
  @moduletag :tcp
  alias Valimc.Menus.Inventory
  alias Valimc.Player.GameMode
  alias Valimc.Protocol.{ItemStack, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.{TestConn, TestPlayer, TestWait}
  alias Valimc.World.Maps

  setup do
    ctx = TestPlayer.scope("Map", {72_500, 1410})
    {:ok, inventory} = Inventory.creative(Inventory.new(), 36, ItemStack.new("map"))

    player =
      Map.merge(ctx.pose, %{
        game_mode: GameMode.new(:survival),
        abilities: Valimc.Player.Abilities.for_mode(:survival)
      })

    TestPlayer.save(ctx, player, inventory)
    ctx
  end

  defp update(client) do
    {body, client} = Client.await(client, :play, "map_item_data")
    {id, <<scale, locked, rest::binary>>} = Wire.take_varint(body)
    {marks, rest} = marks(rest)

    patch =
      case rest do
        <<0>> ->
          nil

        <<width, height, x, y, rest::binary>> ->
          {size, colours} = Wire.take_varint(rest)
          ^size = byte_size(colours)
          {x, y, width, height, colours}
      end

    {%{id: id, scale: scale, locked: locked, marks: marks, patch: patch}, client}
  end

  defp marks(<<0, rest::binary>>), do: {nil, rest}

  defp marks(<<1, rest::binary>>) do
    {count, rest} = Wire.take_varint(rest)

    Enum.map_reduce(List.duplicate(nil, count), rest, fn _, rest ->
      {type, <<x::signed, y::signed, rotation, 0, rest::binary>>} = Wire.take_varint(rest)
      {{type, x, y, rotation}, rest}
    end)
  end

  defp until(client, fun) do
    {update, client} = update(client)
    if fun.(update), do: {update, client}, else: until(client, fun)
  end

  test "an empty map becomes one that draws while it is held", ctx do
    {client, pid} = TestPlayer.login(ctx)

    Client.send_packet(client, :play, "use_item", [
      <<0>>,
      Wire.varint(1),
      <<0.0::float-32, 0.0::float-32>>
    ])

    held = fn -> Inventory.get(TestConn.state(pid).inventory, 36) end
    TestWait.until(fn -> held.() != ItemStack.new("map") end)
    assert %{count: 1, components: %{"minecraft:map_id" => id}} = held.()
    assert held.().item_id == ItemStack.new("filled_map").item_id

    %{x: x, z: z} = header = Maps.header(id)
    assert %{scale: 0, locked: false, dimension: "minecraft:overworld"} = header
    assert abs(ctx.pose.x - x) <= 64 and abs(ctx.pose.z - z) <= 64

    # The first packet has the whole map and the player on it.
    TestPlayer.tick(pid)
    {first, client} = update(client)
    assert %{id: ^id, scale: 0, locked: 0, patch: {0, 0, 128, 128, _}} = first
    assert [{0, mark_x, mark_y, 0}] = first.marks
    assert mark_x == trunc((ctx.pose.x - x) * 2 + 0.5)
    assert mark_y == trunc((ctx.pose.z - z) * 2 + 0.5)

    # A sixteenth of the columns a tick: the superflat world's grass around it.
    {_, client} = until(client, &(&1.patch != nil))
    TestWait.until(fn -> count(Maps.data(id).colours) > 8_000 end)
    colours = Maps.data(id).colours
    assert colours |> :binary.bin_to_list() |> Enum.uniq() |> Enum.sort() |> hd() == 0
    grass = :binary.at(colours, (floor(ctx.pose.z) - z + 64) * 128 + floor(ctx.pose.x) - x + 64)
    assert div(grass, 4) == 1

    # In the inventory it shows where the player goes, and draws no more.
    TestConn.replace(pid, fn s ->
      slots = s.inventory.slots |> Map.delete(36) |> Map.put(20, s.inventory.slots[36])

      %{
        s
        | inventory: %{s.inventory | slots: slots},
          player: %{s.player | yaw: 90.0}
      }
    end)

    TestPlayer.tick(pid)
    {turned, _client} = until(client, &match?([{0, _, _, 4}], &1.marks))
    assert turned.id == id

    # Put away, the player is no longer on it, and nobody ticks it.
    TestConn.replace(pid, fn s -> %{s | inventory: %{s.inventory | slots: %{}}} end)
    TestPlayer.tick(pid)
    TestWait.until(fn -> Maps.data(id).marks == %{} end)
    assert Maps.row(id, ctx.uuid) == nil
  end

  test "a player who leaves is taken off its map", ctx do
    id =
      Maps.create(
        Maps.MapData.fresh("minecraft:overworld", floor(ctx.pose.x), floor(ctx.pose.z), 4)
      )

    map = %{ItemStack.new("filled_map") | components: %{"minecraft:map_id" => id}}
    {client, pid} = TestPlayer.login(ctx)

    TestConn.replace(pid, fn s ->
      %{s | inventory: %{s.inventory | slots: %{45 => map, 36 => map}}}
    end)

    TestPlayer.tick(pid)
    # Each stack has a packet of its own, and both hands draw.
    {%{scale: 4, patch: {0, 0, 128, 128, _}}, client} = update(client)
    TestWait.until(fn -> Maps.data(id).marks != %{} end)
    assert Maps.row(id, ctx.uuid).held == 2
    Client.close(client)
    TestWait.until(fn -> Maps.row(id, ctx.uuid) == nil and Maps.data(id).marks == %{} end)
  end

  # VMC-051d3.
  test "a map in a frame shows to who sees it, and a banner is marked on it", ctx do
    {fx, fy, fz} = frame = {floor(ctx.pose.x) + 2, floor(ctx.pose.y), floor(ctx.pose.z)}
    id = Maps.create(Maps.MapData.fresh("minecraft:overworld", fx, fz, 0))
    map = %{ItemStack.new("filled_map") | components: %{"minecraft:map_id" => id}}
    {client, pid} = TestPlayer.login(ctx)
    source = %{Valimc.Commands.Source.rcon() | dimension: :overworld, position: {fx, fy, fz}}

    Valimc.Commands.run(
      source,
      "summon item_frame #{fx} #{fy} #{fz} {Facing:1b,Item:{id:\"minecraft:filled_map\"," <>
        "count:1,components:{\"minecraft:map_id\":#{id}}}}"
    )

    assert Valimc.Commands.Source.collect(source) =~ "Summoned"

    # The whole map, with the frame on it and not the player, who does not carry it.
    {%{patch: {0, 0, 128, 128, _}, marks: [{1, _, _, _}]}, client} = update(client)
    assert %{frames: frames} = Maps.data(id)
    assert Map.keys(frames) == [frame]
    assert %{count: 0, held: 0, frames: [entity]} = Maps.row(id, ctx.uuid)

    # Used on a banner, a copy marks it for the frame too.
    banner = {fx, fy, fz + 1}
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    {:ok, seen} = Valimc.World.Region.observe_blocks(owner, [banner])

    {:ok, _} =
      Valimc.World.Region.set_blocks(owner, seen.fence, %{
        banner => Valimc.Data.Blocks.default_state("red_banner")
      })

    TestConn.replace(pid, fn s -> %{s | inventory: %{s.inventory | slots: %{36 => map}}} end)
    use_on(client, banner, 1)
    TestWait.until(fn -> Map.keys(Maps.data(id).banners) == [banner] end)
    TestPlayer.tick(pid)
    {%{marks: marks}, client} = until(client, &(&1.marks != nil and length(&1.marks) == 3))
    assert Enum.sort(Enum.map(marks, &elem(&1, 0))) |> Enum.take(2) == [0, 1]
    assert Maps.header(id).scale == 0

    # Used again, it comes off.
    use_on(client, banner, 2)
    TestWait.until(fn -> Maps.data(id).banners == %{} end)

    # The map out of its frame: no frame on it, and nothing more to watch.
    Client.send_packet(client, :play, "attack", Wire.varint(entity))
    TestWait.until(fn -> Maps.data(id).frames == %{} end)
    TestWait.until(fn -> Maps.row(id, ctx.uuid).frames == [] end)
    Client.close(client)
    TestWait.until(fn -> Maps.row(id, ctx.uuid) == nil end)
  end

  defp use_on(client, at, sequence) do
    Client.send_packet(client, :play, "use_item_on", [
      Wire.varint(0),
      Wire.position(at),
      Wire.varint(1),
      <<0.5::float-32, 0.5::float-32, 0.5::float-32, 0, 0>>,
      Wire.varint(sequence)
    ])
  end

  defp count(colours), do: for(<<c <- colours>>, c != 0, reduce: 0, do: (n -> n + 1))
end
