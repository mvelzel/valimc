defmodule Valimc.CushionConnectionTest do
  @moduledoc """
  A cushion over the wire (VMC-034r): one player lays it, sits and gets up,
  leaves the game on it and comes back on it; another sees it and who sits
  there, finds it taken, and breaks it.
  """
  use ExUnit.Case, async: false
  @moduletag :tcp
  alias Valimc.Data.Blocks
  alias Valimc.Menus.Inventory
  alias Valimc.Protocol.{ItemStack, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.{TestPlayer, TestRegion, TestScope, TestWait, TestWorld}

  setup do
    ctx = TestPlayer.scope("Sitter", {162_000, 2105}, survival: {2, false})
    TestScope.isolate([ctx.key], item_simulation: true)

    TestPlayer.save(ctx, survivor(ctx), %Inventory{
      slots: %{36 => ItemStack.new("red_cushion", 2)}
    })

    ctx
  end

  defp survivor(ctx) do
    Map.merge(ctx.pose, %{
      living: %Valimc.Living{health: %Valimc.Living.Health{value: 20.0}},
      game_mode: Valimc.Player.GameMode.new(:survival),
      abilities: Valimc.Player.Abilities.for_mode(:survival),
      motion: %Valimc.Player.Motion{},
      last_death: nil,
      food: %Valimc.Player.Food{}
    })
  end

  defp another(ctx) do
    other = TestPlayer.scope("Watcher", {162_000, 2105}, survival: {2, false})
    Application.put_env(:valimc, :world_path, ctx.base)
    other = %{other | base: ctx.base, path: Valimc.Player.Storage.path(ctx.base, other.uuid)}
    TestPlayer.save(other, survivor(ctx), Inventory.new())
    other
  end

  defp player(pid), do: TestPlayer.state(pid).player
  defp varint(value), do: IO.iodata_to_binary(Wire.varint(value))

  defp interact(client, id),
    do: Client.send_packet(client, :play, "interact", [varint(id), varint(0), <<0, 0>>])

  defp seated(client, id, riders) do
    wanted =
      IO.iodata_to_binary([varint(id), varint(length(riders)), Enum.map(riders, &varint/1)])

    {body, client} = Client.await(client, :play, "set_passengers")
    if body == wanted, do: client, else: seated(client, id, riders)
  end

  # Reads until the cushion is spawned: its id and what is left of the packet.
  defp spawned(client) do
    {body, client} = Client.await(client, :play, "add_entity")
    {id, <<_uuid::128, rest::binary>>} = Wire.take_varint(body)
    {type, <<x::float-64, y::float-64, z::float-64, _::binary>>} = Wire.take_varint(rest)

    if type == Valimc.Data.EntityTypes.id("minecraft:cushion"),
      do: {id, {x, y, z}, client},
      else: spawned(client)
  end

  test "one lays and sits on a cushion, another finds it taken and breaks it", ctx do
    {client, pid} = TestPlayer.login(ctx)
    there = another(ctx)
    {watcher, other} = TestPlayer.login(there)
    {x, z} = {floor(ctx.pose.x) + 2, floor(ctx.pose.z)}
    :ok = Valimc.TestBlocks.set({x, 63, z}, Blocks.default_state("stone"))

    Client.send_packet(client, :play, "use_item_on", [
      varint(0),
      Wire.position({x, 63, z}),
      varint(1),
      <<0.5::float-32, 1.0::float-32, 0.5::float-32, 0, 0>>,
      varint(1)
    ])

    {id, at, client} = spawned(client)
    {^id, ^at, watcher} = spawned(watcher)
    assert at == {x + 0.5, 64.0, z + 0.5}
    TestWait.until(fn -> TestPlayer.state(pid).inventory.slots[36].count == 1 end)

    me = player(pid).entity_id
    interact(client, id)
    client = seated(client, id, [me])
    watcher = seated(watcher, id, [me])
    TestWait.until(fn -> player(pid)[:vehicle] && not TestPlayer.state(pid).teleport_pending end)
    # Taken: a cushion has one place.
    interact(watcher, id)
    watcher = Client.barrier(watcher)
    assert player(other)[:vehicle] == nil

    # Sneaking gets up, on top of it.
    Client.send_packet(client, :play, "player_input", <<32>>)
    client = seated(client, id, [])
    watcher = seated(watcher, id, [])
    TestWait.until(fn -> player(pid).vehicle == nil end)
    assert player(pid).y > 64.0
    Client.send_packet(client, :play, "player_input", <<0>>)
    Client.barrier(client)

    # The other sits, and leaves the game: the cushion goes along and comes back.
    interact(watcher, id)
    watcher = seated(watcher, id, [player(other).entity_id])
    {:ok, owner} = TestWorld.owner(ctx.key)

    cushion = fn ->
      entries = TestRegion.section(owner).entities.store.entries

      Enum.find_value(entries, fn {id, e} ->
        if match?(%{body: %{type: "minecraft:cushion"}}, e), do: {id, e.body}
      end)
    end

    Client.close(watcher)
    TestWait.until(fn -> cushion.() == nil end)
    {watcher, other} = TestPlayer.login(there)

    {id, body} =
      TestWait.until(fn ->
        TestPlayer.tick(other)
        cushion.()
      end)

    rider = player(other).entity_id
    TestWait.until(fn -> match?([{_, ^rider, :player}], elem(cushion.(), 1).passengers) end)
    assert body.data.colour == "red"
    assert player(other).vehicle

    # Broken under it, it stands again and the item is on the floor.
    Client.send_packet(client, :play, "attack", varint(id))
    TestWait.until(fn -> cushion.() == nil and player(other).vehicle == nil end)
    Client.barrier(watcher)
  end
end
