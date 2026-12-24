defmodule Valimc.MobLeadConnectionTest do
  @moduledoc """
  Leads from mob to mob over the wire (VMC-043n4): a player leads a cow, ties
  it to a horse by hand while sneaking and cuts it off with shears. Another
  sees each link, and one who joins later is told of it with the cow, before
  its client knows the horse. A boat goes on a lead the same way (VMC-097b).
  """
  use ExUnit.Case, async: false
  @moduletag :tcp
  @moduletag timeout: 180_000

  alias Valimc.Entity.{Body, Store}
  alias Valimc.Menus.Inventory
  alias Valimc.Protocol.{Data, ItemStack, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.{TestPlayer, TestScope, TestWait, TestWorld}
  alias Valimc.World.Region

  @cow <<6::128>>
  @horse <<7::128>>

  setup do
    ctx = TestPlayer.scope("Leader", {149_000, 991}, survival: {2, false})
    TestScope.isolate(TestScope.neighborhood(ctx.key), item_simulation: true)
    ctx
  end

  # Another player in the same world, who stands beside them.
  defp another(ctx, name) do
    other = TestPlayer.scope(name, {149_000, 991})
    Application.put_env(:valimc, :world_path, ctx.base)
    other = %{other | base: ctx.base, path: Valimc.Player.Storage.path(ctx.base, other.uuid)}
    TestPlayer.save(other, %{ctx.pose | z: ctx.pose.z + 3.0}, Inventory.new())
    other
  end

  defp leader(ctx) do
    ctx.pose
    |> Map.merge(%{
      living: %Valimc.Living{health: %Valimc.Living.Health{value: 20.0}},
      game_mode: Valimc.Player.GameMode.new(:survival),
      abilities: Valimc.Player.Abilities.for_mode(:survival),
      motion: %Valimc.Player.Motion{},
      last_death: nil,
      food: %Valimc.Player.Food{}
    })
  end

  # A mob that stays where it stands.
  defp put(ctx, type, uuid, dx) do
    {:ok, owner} = TestWorld.owner(ctx.key)
    {:ok, body} = Body.new(type)
    at = {ctx.pose.x + dx, 64.0, ctx.pose.z}
    :ok = Region.drop_items(owner, [Store.body_record(put_in(body.mob.no_ai, true), uuid, at)])
    TestWait.until(fn -> entry(ctx, uuid) end).entity.entity_id
  end

  defp entry(ctx, uuid) do
    {:ok, owner} = TestWorld.owner(ctx.key)
    store = Valimc.TestRegion.section(owner).entities.store

    case Store.find(store, uuid) do
      {:ok, {_, id, _}} -> store.entries[id]
      _ -> nil
    end
  end

  defp select(client, pid, slot) do
    Client.send_packet(client, :play, "set_carried_item", <<slot::16>>)
    TestWait.until(fn -> TestPlayer.state(pid).inventory.selected == slot end)
    client
  end

  defp interact(client, id, sneaking) do
    use = [Wire.varint(id), Wire.varint(0), <<0, sneaking>>]
    Client.send_packet(client, :play, "interact", use)
  end

  defp link(client, id, holder) do
    {body, client} = Client.await(client, :play, "set_entity_link")
    assert <<^id::signed-32, ^holder::signed-32>> = body
    client
  end

  # The spawns and links a client is sent, until the last of `ids` spawned.
  defp shown(client, ids, seen \\ []) do
    {id, body, client} = Client.read(client)
    packet = Data.name(:play, :clientbound, id)

    seen =
      case packet do
        "add_entity" -> [{:spawn, elem(Wire.take_varint(body), 0)} | seen]
        "set_entity_link" -> [body | seen]
        _ -> seen
      end

    client = Client.auto_reply(client, :play, packet, body)

    if Enum.all?(ids, &({:spawn, &1} in seen)),
      do: {Enum.reverse(seen), client},
      else: shown(client, ids, seen)
  end

  test "a player ties a cow to a horse and cuts it off again, as others see", ctx do
    slots = %{36 => ItemStack.new("lead", 2), 38 => ItemStack.new("shears")}
    TestPlayer.save(ctx, leader(ctx), %Inventory{slots: slots})
    {client, pid} = TestPlayer.login(ctx)
    {watcher, _} = TestPlayer.login(another(ctx, "Watcher"))
    cow = put(ctx, "minecraft:cow", @cow, 2.0)
    horse = put(ctx, "minecraft:horse", @horse, -2.0)
    assert cow < horse
    me = TestPlayer.state(pid).player.entity_id

    client = client |> Client.await_spawn(cow) |> Client.await_spawn(horse)
    watcher = watcher |> Client.await_spawn(cow) |> Client.await_spawn(horse)

    interact(client, cow, 0)
    TestWait.until(fn -> TestPlayer.state(pid).inventory.slots[36].count == 1 end)
    client = link(client, cow, me)
    watcher = link(watcher, cow, me)

    # By hand, sneaking: the rest of the leads stay in the hand.
    interact(client, horse, 1)
    client = link(client, cow, horse)
    watcher = link(watcher, cow, horse)
    assert %{holder: {:mob, @horse}} = entry(ctx, @cow).body.leash
    assert entry(ctx, @horse).body.leash == nil
    assert TestPlayer.state(pid).inventory.slots[36].count == 1

    # One who joins now hears of the lead with the cow, before the horse.
    {_, late} = Client.login(another(ctx, "Late").name)
    {seen, late} = shown(late, [cow, horse])
    Client.close(late)
    seen = for s <- seen, s in [{:spawn, cow}, {:spawn, horse}] or is_binary(s), do: s
    assert seen == [{:spawn, cow}, <<cow::signed-32, horse::signed-32>>, {:spawn, horse}]

    client = select(client, pid, 2)
    interact(client, horse, 0)
    client = link(client, cow, 0)
    link(watcher, cow, 0)
    assert entry(ctx, @cow).body.leash == nil
    TestWait.until(fn -> TestPlayer.state(pid).inventory.slots[38].components != %{} end)
    Client.barrier(client)
  end

  test "a player leads a boat, ties it to a horse and lets it go, as others see", ctx do
    slots = %{36 => ItemStack.new("lead", 2)}
    TestPlayer.save(ctx, leader(ctx), %Inventory{slots: slots})
    {client, pid} = TestPlayer.login(ctx)
    {watcher, _} = TestPlayer.login(another(ctx, "Watcher"))
    {:ok, owner} = TestWorld.owner(ctx.key)
    {:ok, body} = Body.new("minecraft:oak_boat")
    at = {ctx.pose.x + 2.5, 64.0, ctx.pose.z}
    :ok = Region.place_vehicle(owner, Store.body_record(body, @cow, at))
    boat = TestWait.until(fn -> entry(ctx, @cow) end).entity.entity_id
    horse = put(ctx, "minecraft:horse", @horse, -2.0)
    me = TestPlayer.state(pid).player.entity_id

    client = client |> Client.await_spawn(boat) |> Client.await_spawn(horse)
    watcher = watcher |> Client.await_spawn(boat) |> Client.await_spawn(horse)

    # The lead goes on it, and nobody gets in.
    interact(client, boat, 0)
    client = link(client, boat, me)
    watcher = link(watcher, boat, me)
    TestWait.until(fn -> TestPlayer.state(pid).inventory.slots[36].count == 1 end)
    assert TestPlayer.state(pid).player[:vehicle] == nil

    interact(client, horse, 1)
    client = link(client, boat, horse)
    watcher = link(watcher, boat, horse)

    {_, late} = Client.login(another(ctx, "Late").name)
    {seen, late} = shown(late, [boat, horse])
    Client.close(late)
    assert <<boat::signed-32, horse::signed-32>> in seen

    # Another lead takes it back, and it stays the player's as time goes by.
    interact(client, boat, 0)
    client = link(client, boat, me)
    watcher = link(watcher, boat, me)
    Process.sleep(200)
    assert %{holder: {:player, _}, restored: false} = entry(ctx, @cow).body.data.leash

    # Whatever the hand holds, its holder lets it go.
    interact(client, boat, 0)
    client = link(client, boat, 0)
    link(watcher, boat, 0)
    assert entry(ctx, @cow).body.data.leash == nil
    Client.barrier(client)
  end
end
