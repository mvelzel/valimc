defmodule Valimc.FishingConnectionTest do
  @moduledoc """
  Fishing over the wire (VMC-034q): a hook cast over a section's border sticks
  to a cow there, which the reel pulls, as the angler and another player see;
  one that bobs is bitten and lands its catch; a rod put away ends it. No
  record of a hook is ever kept.
  """
  use ExUnit.Case, async: false
  @moduletag :tcp
  @moduletag timeout: 180_000

  alias Valimc.Data.Blocks
  alias Valimc.Entity.{Body, Store}
  alias Valimc.Menus.Inventory
  alias Valimc.Protocol.{ItemStack, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.{TestPlayer, TestRegion, TestScope, TestWait, TestWorld}
  alias Valimc.World.Region

  @cow <<6::128>>

  setup do
    ctx = TestPlayer.scope("Angler", {147_000, 991}, survival: {2, false})
    TestScope.isolate(TestScope.neighborhood(ctx.key), item_simulation: true)
    {sx, _} = ctx.key
    # Just before the border of the section to the east.
    ctx = put_in(ctx.pose.x, (sx + 1) * 128 - 1.5)
    slots = %{36 => ItemStack.new("fishing_rod"), 38 => ItemStack.new("stick")}

    player =
      Map.merge(ctx.pose, %{
        living: %Valimc.Living{health: %Valimc.Living.Health{value: 20.0}},
        game_mode: Valimc.Player.GameMode.new(:survival),
        abilities: Valimc.Player.Abilities.for_mode(:survival),
        motion: %Valimc.Player.Motion{},
        last_death: nil,
        food: %Valimc.Player.Food{}
      })

    TestPlayer.save(ctx, player, %Inventory{slots: slots})
    ctx
  end

  defp another(ctx, name) do
    other = TestPlayer.scope(name, {147_000, 991})
    Application.put_env(:valimc, :world_path, ctx.base)
    other = %{other | base: ctx.base, path: Valimc.Player.Storage.path(ctx.base, other.uuid)}
    TestPlayer.save(other, %{ctx.pose | z: ctx.pose.z + 3.0}, Inventory.new())
    other
  end

  defp beside(%{key: {sx, sz}}), do: {sx + 1, sz}

  defp store(key) do
    {:ok, owner} = TestWorld.owner(key)
    TestRegion.section(owner).entities.store
  end

  # The angler's hook, `{section, entry}`, wherever it is.
  defp hook(ctx) do
    Enum.find_value([ctx.key, beside(ctx)], fn key ->
      Enum.find_value(store(key).entries, fn {_, entry} ->
        if match?(%{body: %{type: "minecraft:fishing_bobber"}}, entry), do: {key, entry}
      end)
    end)
  end

  defp use_rod(client, pitch) do
    use = [Wire.varint(0), Wire.varint(1), <<-90.0::float-32, pitch::float-32>>]
    Client.send_packet(client, :play, "use_item", IO.iodata_to_binary(use))
  end

  # The hook's spawn, which names its angler: its id.
  defp spawned(client, angler) do
    {body, client} = Client.await(client, :play, "add_entity")
    {id, <<_uuid::128, rest::binary>>} = Wire.take_varint(body)
    {type, _} = Wire.take_varint(rest)

    if type == Valimc.Data.EntityTypes.id("minecraft:fishing_bobber") do
      assert String.ends_with?(body, IO.iodata_to_binary(Wire.varint(angler)))
      {id, client}
    else
      spawned(client, angler)
    end
  end

  # Reads until `packet` of the entity `id` holds `bytes`.
  defp shown(client, packet, id, bytes) do
    {body, client} = Client.await(client, :play, packet, 3_000)

    if match?({^id, _}, Wire.take_varint(body)) and :binary.match(body, bytes) != :nomatch,
      do: client,
      else: shown(client, packet, id, bytes)
  end

  defp gone(client, id) do
    {body, client} = Client.await(client, :play, "remove_entities", 3_000)
    if :binary.match(body, varint(id)) != :nomatch, do: client, else: gone(client, id)
  end

  defp varint(id), do: IO.iodata_to_binary(Wire.varint(id))
  defp damage(pid), do: TestPlayer.state(pid).inventory.slots[36].components["minecraft:damage"]

  test "a hook crosses a border, sticks to a cow and pulls it, as others see", ctx do
    {client, pid} = TestPlayer.login(ctx)
    {watcher, _} = TestPlayer.login(another(ctx, "Watcher"))
    me = TestPlayer.state(pid).player.entity_id
    {:ok, owner} = TestWorld.owner(beside(ctx))
    {:ok, body} = Body.new("minecraft:cow")
    at = {ctx.pose.x + 5.0, 64.0, ctx.pose.z}
    :ok = Region.drop_items(owner, [Store.body_record(put_in(body.mob.no_ai, true), @cow, at)])
    find = fn -> store(beside(ctx)).uuids[@cow] end
    cow = TestWait.until(find)
    client = Client.await_spawn(client, cow)

    use_rod(client, 10.0)
    {id, client} = spawned(client, me)
    {^id, watcher} = spawned(watcher, me)
    held = <<8, 1, varint(cow + 1)::binary>>
    client = shown(client, "set_entity_data", id, held)
    watcher = shown(watcher, "set_entity_data", id, held)
    {key, %{entity: %{entity_id: ^id, uuid: uuid}}} = hook(ctx)
    assert key == beside(ctx)
    # What the section saves knows nothing of it.
    refute Enum.any?(Store.records(store(key)), &(&1.uuid == uuid))

    use_rod(client, 10.0)
    {event, client} = Client.await(client, :play, "entity_event", 3_000)
    assert event == <<id::signed-32, 31>>
    client = gone(client, id)
    gone(watcher, id)
    assert {vx, _, _} = store(key).entries[cow].body.velocity
    # It slows down again from the pull on.
    assert vx < -0.05
    assert damage(pid) == 5
    assert hook(ctx) == nil

    # Another cast, whose rod is then put away.
    use_rod(client, -40.0)
    {id, client} = spawned(client, me)
    Client.send_packet(client, :play, "set_carried_item", <<2::16>>)
    gone(client, id)
    TestWait.until(fn -> hook(ctx) == nil end)
  end

  test "a hook turns a fireball and stays on it (VMC-060a)", ctx do
    {client, pid} = TestPlayer.login(ctx)
    me = TestPlayer.state(pid).player
    {:ok, owner} = TestWorld.owner(beside(ctx))
    {:ok, ball} = Body.new("minecraft:fireball")
    at = {ctx.pose.x + 5.0, 64.3, ctx.pose.z}
    :ok = Region.drop_items(owner, [Store.body_record(ball, @cow, at)])
    find = fn -> store(beside(ctx)).uuids[@cow] end
    client = Client.await_spawn(client, TestWait.until(find))

    use_rod(client, 10.0)

    TestWait.until(fn ->
      ball =
        Enum.find_value([ctx.key, beside(ctx)], fn key ->
          Enum.find(Map.values(store(key).entries), &(&1.entity.uuid == @cow))
        end)

      match?(
        %{body: %{velocity: {vx, _, _}, data: %{owner: %{uuid: uuid}}}}
        when vx > 0.05 and uuid == me.uuid,
        ball
      )
    end)
  end

  test "a hook in water waits for a bite, and the reel lands the catch", ctx do
    {client, pid} = TestPlayer.login(ctx)
    me = TestPlayer.state(pid).player.entity_id
    water = Blocks.default_state("water")
    {x, z} = {floor(ctx.pose.x), floor(ctx.pose.z)}
    # Deep enough that a bite does not pull the hook to the ground, where the reel wears more.
    pool = for dx <- 2..6, y <- 61..63, dz <- -2..2, do: {x + dx, y, z + dz}
    Enum.each(pool, &(:ok = Valimc.TestBlocks.set(&1, water)))

    use_rod(client, 30.0)
    {id, client} = spawned(client, me)

    {key, _} =
      TestWait.until(fn ->
        with {_, %{body: %{data: %{state: :bobbing, until_lured: n}}}} = hook when n > 0 <-
               hook(ctx),
             do: hook,
             else: (_ -> nil)
      end)

    # The fish that would come in half a minute is about to bite.
    {:ok, owner} = TestWorld.owner(key)

    TestRegion.replace_section(owner, fn section ->
      update_in(section.entities.store.entries[id].body.data, fn data ->
        %{data | until_lured: 0, until_hooked: 1}
      end)
    end)

    client = shown(client, "set_entity_data", id, <<9, 8, 1>>)
    use_rod(client, 30.0)
    client = gone(client, id)
    assert damage(pid) == 1

    # The catch comes to the angler, and with it an orb's worth of experience.
    catch_of = fn ->
      Enum.find_value([ctx.key, beside(ctx)], fn key ->
        entries = Map.values(store(key).entries)
        Enum.find(entries, &(&1.kind == :item))
      end)
    end

    held = fn -> map_size(TestPlayer.state(pid).inventory.slots) > 2 end
    TestWait.until(fn -> catch_of.() || held.() end)
    Client.barrier(client)
  end
end
