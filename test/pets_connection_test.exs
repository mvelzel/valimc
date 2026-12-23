defmodule Valimc.PetsConnectionTest do
  @moduledoc """
  A player and its parrot through a connection (VMC-043h): the parrot sits
  down on its owner's shoulder, its client is told, it is saved there and
  comes back with its owner, and stands on the ground again once the owner is
  hurt. A cookie kills it. How cats, ocelots and parrots behave is the
  vanilla stages' (`tame`, `animals`).
  """
  use ExUnit.Case, async: false
  @moduletag :tcp
  @moduletag timeout: 120_000

  alias Valimc.Entity.{Body, EntityTag, Store}
  alias Valimc.Menus.Inventory
  alias Valimc.Player.GameMode
  alias Valimc.Protocol.{EntityPackets, ItemStack, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.{TestConn, TestPlayer, TestWait}
  alias Valimc.World.Region

  @parrot <<11::128>>

  setup do
    ctx = TestPlayer.scope("Pets", {153_000, 997}, survival: {2, false})
    Valimc.TestScope.isolate(Valimc.TestScope.neighborhood(ctx.key), item_simulation: true)
    ctx
  end

  defp parrots(owner) do
    for {id, %{kind: :mob, native: ref, body: %{type: "minecraft:parrot"}}} <-
          Valimc.TestRegion.section(owner).entities.store.entries,
        [record] = Valimc.Native.mob_section_records(ref, [id]),
        do: {id, record}
  end

  defp put(owner, position, data) do
    {:ok, body} = Body.new("minecraft:parrot")
    {patch, left} = EntityTag.read("minecraft:parrot", data)
    true = left == %{}
    body = EntityTag.apply(body, patch)
    :ok = Region.drop_items(owner, [Store.body_record(body, @parrot, position)])
  end

  # Glass round the player, so the parrot stays with it.
  defp pen(owner, {x, y, z}) do
    glass = Valimc.Data.Blocks.default_state("glass")

    edits =
      for dx <- -1..1, dz <- -1..1, dy <- 0..2, dy == 2 or {dx, dz} != {0, 0}, into: %{} do
        {{x + dx, y + dy, z + dz}, glass}
      end

    {:ok, observed} = Region.observe_blocks(owner, Map.keys(edits))
    {:ok, _} = Region.set_blocks(owner, observed.fence, edits)
  end

  # The client stands on the ground, as a real one keeps saying.
  defp stand(client) do
    Client.send_packet(client, :play, "move_player_status_only", <<1>>)
    Client.send_packet(client, :play, "client_tick_end", <<>>)
  end

  defp shoulders(client, id, left, right) do
    {_, payload} = EntityPackets.metadata(id, shoulder_left: left, shoulder_right: right)
    payload = IO.iodata_to_binary(payload)
    {body, client} = Client.await(client, :play, "set_entity_data", 3000)
    if body == payload, do: client, else: shoulders(client, id, left, right)
  end

  test "a parrot sits on its owner, is saved with it, leaves it and dies of a cookie", ctx do
    %{x: x, z: z} = ctx.pose
    uuid = ctx.uuid

    player = %{
      living: %Valimc.Living{health: %Valimc.Living.Health{value: 20.0}},
      x: x,
      y: 64.0,
      z: z,
      yaw: -90.0,
      pitch: 0.0,
      game_mode: GameMode.new(:survival),
      abilities: Valimc.Player.Abilities.for_mode(:survival),
      motion: %Valimc.Player.Motion{},
      last_death: nil,
      food: %Valimc.Player.Food{}
    }

    TestPlayer.save(ctx, player, %Inventory{
      slots: %{36 => %{ItemStack.new("cookie") | count: 2}}
    })

    {client, pid} = TestPlayer.login(ctx)
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    pen(owner, {floor(x), 64, floor(z)})
    put(owner, {x, 64.0, z}, %{"Owner" => {:int_array, uuid}, "Variant" => {:int, 3}})
    TestWait.until(fn -> match?([_], parrots(owner)) end)

    # A hundred ticks in the world, longer on a loaded host, then it sits down.
    stand(client)
    TestWait.until(fn -> TestPlayer.state(pid).player.shoulders != %{} end)
    %{shoulders: %{left: bird} = shoulders, entity_id: id} = TestPlayer.state(pid).player
    assert %{uuid: @parrot, data: %{variant: 3, owner: ^uuid}} = bird
    assert map_size(shoulders) == 1

    # `/data` reads it as vanilla saves it.
    assert %{"ShoulderEntityLeft" => {:compound, saved}} =
             Valimc.Player.PlayerTag.read(TestPlayer.state(pid))

    assert %{"id" => {:string, "minecraft:parrot"}, "Variant" => {:int, 3}, "Owner" => _} = saved
    assert parrots(owner) == []
    client = shoulders(client, id, 3, nil)

    # Its owner leaves with it and comes back with it.
    Client.close(client)
    TestWait.until(fn -> not Process.alive?(pid) end)
    assert parrots(owner) == []

    {client, pid} =
      TestPlayer.login(ctx,
        before_load: fn client, pid ->
          shoulders(client, TestPlayer.state(pid).player.entity_id, 3, nil)
        end
      )

    assert %{shoulders: %{left: ^bird}, entity_id: id} = TestPlayer.state(pid).player

    TestConn.fall_damage(pid, 1.0)
    TestWait.until(fn -> match?([_], parrots(owner)) end)
    assert TestPlayer.state(pid).player.shoulders == %{}
    [{parrot, record}] = parrots(owner)
    assert %{uuid: @parrot, data: %{variant: 3, owner: ^uuid, tame: true}} = record
    client = shoulders(client, id, nil, nil)

    Client.send_packet(client, :play, "interact", [Wire.varint(parrot), Wire.varint(0), <<0, 0>>])
    TestWait.until(fn -> parrots(owner) == [] end)
    assert TestPlayer.state(pid).inventory.slots[36].count == 1
    assert TestPlayer.state(pid).player.shoulders == %{}
  end

  test "a sitting cat keeps the chest under it shut", ctx do
    {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    {x, z} = {floor(ctx.pose.x), floor(ctx.pose.z)}
    {:ok, body} = Body.new("minecraft:cat")

    for {n, dx, sitting} <- [{21, 0, 1}, {22, 3, 0}] do
      {patch, left} =
        EntityTag.read("minecraft:cat", %{
          "Owner" => {:int_array, ctx.uuid},
          "Sitting" => {:byte, sitting},
          "NoAI" => {:byte, 1}
        })

      assert left == %{}
      at = {x + dx + 0.5, 64.875, z + 0.5}
      record = Store.body_record(EntityTag.apply(body, patch), <<n::128>>, at)
      :ok = Region.drop_items(owner, [record])
    end

    section = Valimc.TestRegion.section(owner)
    assert Valimc.World.ChestMenus.cat_on?(section, {x, 64, z})
    refute Valimc.World.ChestMenus.cat_on?(section, {x + 1, 64, z})
    refute Valimc.World.ChestMenus.cat_on?(section, {x + 3, 64, z})

    chest = Valimc.Data.Blocks.default_state("chest")
    air = Valimc.Data.Blocks.default_state("air")
    assert Valimc.Menus.MenuAccess.provider?(chest, true, air, false)
    refute Valimc.Menus.MenuAccess.provider?(chest, true, :cat, false)
  end
end
