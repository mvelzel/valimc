defmodule Valimc.BeaconConnectionTest do
  @moduledoc """
  A beacon through a connection (VMC-045b1): its pyramid lights it, its menu
  takes a payment for an effect, the effect reaches who stands near it, what
  the menu still holds is thrown out, and a covered beam gives nothing. The
  rules are the `beacon` stage's.
  """
  use ExUnit.Case, async: false
  @moduletag :tcp

  alias Valimc.Data.EffectTypes
  alias Valimc.Menus.Inventory
  alias Valimc.Protocol.{ItemStack, ItemTypes, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.{TestBlocks, TestPlayer, TestWait}

  @speed EffectTypes.id("speed")
  @regeneration EffectTypes.id("regeneration")

  setup do
    ctx = TestPlayer.scope("Beacon", {191_000, 1034}, survival: {0, false})
    TestPlayer.tick_rate(200)
    {x, y, z} = beacon = {floor(ctx.pose.x), 64, floor(ctx.pose.z) + 3}
    iron = Valimc.Data.Blocks.default_state("iron_block")
    for dx <- -1..1, dz <- -1..1, do: :ok = TestBlocks.set({x + dx, y - 1, z + dz}, iron)
    :ok = TestBlocks.set(beacon, Valimc.Data.Blocks.default_state("beacon"))
    Map.put(ctx, :beacon, beacon)
  end

  defp join(ctx, slots) do
    player = %{
      living: %Valimc.Living{},
      x: ctx.pose.x,
      y: ctx.pose.y,
      z: ctx.pose.z,
      yaw: 0.0,
      pitch: 0.0,
      game_mode: Valimc.Player.GameMode.new(:survival),
      abilities: Valimc.Player.Abilities.for_mode(:survival),
      motion: %Valimc.Player.Motion{},
      input: %Valimc.Player.Input{},
      last_death: nil,
      food: %Valimc.Player.Food{}
    }

    TestPlayer.save(ctx, player, %Inventory{slots: slots})
    TestPlayer.login(ctx)
  end

  defp use_block(client, ctx) do
    Client.send_packet(client, :play, "use_item_on", [
      Wire.varint(0),
      Wire.position(ctx.beacon),
      <<1, 0.5::float-32, 0.5::float-32, 0.5::float-32, 0, 0, 1>>
    ])
  end

  # The open menu once it shows `levels`.
  defp open(ctx, client, pid, levels) do
    use_block(client, ctx)
    {body, client} = Client.await(client, :play, "open_screen")
    {id, body} = Wire.take_varint(body)
    {type, _title} = Wire.take_varint(body)
    assert type == Valimc.Menus.Menu.type_id("beacon")

    TestWait.until(fn ->
      TestPlayer.tick(pid)
      TestPlayer.state(pid).table_menu.view.levels == levels
    end)

    {id, client}
  end

  defp shift(client, id, slot) do
    Client.send_packet(client, :play, "container_click", [
      Wire.varint(id),
      <<0, slot::signed-16, 0::signed-8>>,
      Wire.varint(ItemTypes.input_id("quick_move")),
      <<0, 0>>
    ])

    Client.sync(client)
  end

  defp choose(client, effect),
    do: Client.send_packet(client, :play, "set_beacon", [<<1>>, Wire.varint(effect), <<0>>])

  defp payment(pid), do: TestPlayer.state(pid).inventory.payments

  test "a payment buys an effect for whoever is near, until the beam is covered", ctx do
    {client, pid} = join(ctx, %{36 => ItemStack.new("diamond"), 37 => ItemStack.new("dirt")})
    {id, client} = open(ctx, client, pid, 1)

    # Dirt pays nothing; the single diamond goes to the slot.
    client = shift(client, id, 29)
    assert payment(pid) == {nil}
    client = shift(client, id, 28)
    assert {%ItemStack{count: 1}} = payment(pid)

    choose(client, @speed)
    TestWait.until(fn -> TestPlayer.state(pid).table_menu.view.primary == @speed end)
    assert payment(pid) == {nil}

    # 11 seconds of Speed I, ambient.
    [{ticks, 0, true, true, true}] =
      TestWait.until(fn -> TestPlayer.living(pid).effects[@speed] end)

    assert ticks in 200..220

    # Stone over it: the next looks at it find no sky.
    {x, y, z} = ctx.beacon
    :ok = TestBlocks.set({x, y + 5, z}, Valimc.Data.Blocks.default_state("stone"))
    TestPlayer.put_living(pid, &%{&1 | effects: %{}})
    Process.sleep(600)
    assert TestPlayer.living(pid).effects == %{}
    :ok = TestBlocks.set({x, y + 5, z}, Valimc.Data.Blocks.default_state("glass"))
    TestWait.until(fn -> TestPlayer.living(pid).effects[@speed] end)
    Client.close(client)
  end

  test "a locked beacon tells who has no key, and opens for one (VMC-051f2)", ctx do
    lock = {:compound, %{"items" => {:string, "stick"}}}
    {x, _, z} = ctx.beacon

    {:ok, owner} =
      Valimc.TestWorld.owner(Valimc.Data.Grid.region_key(Valimc.Data.Grid.chunk_key(x, z)))

    Valimc.TestRegion.replace_section(owner, fn section ->
      tag = {:compound, %{"lock" => lock}}
      {:ok, section} = Valimc.World.Section.BlockData.replace(section, ctx.beacon, tag)
      section
    end)

    {client, pid} = join(ctx, %{36 => ItemStack.new("dirt"), 37 => ItemStack.new("stick")})
    use_block(client, ctx)
    client = heard(client, "minecraft:block.chest.locked")
    assert TestPlayer.state(pid).table_menu == nil

    Client.send_packet(client, :play, "set_carried_item", <<1::16>>)
    {_id, client} = open(ctx, client, pid, 1)
    Client.close(client)
  end

  # The sound's packet, past the beacon's own hum.
  defp heard(client, name) do
    {sound, client} = Client.await(client, :play, "sound")
    if sound =~ name, do: client, else: heard(client, name)
  end

  test "a closed menu throws its payment out", ctx do
    {client, pid} = join(ctx, %{36 => ItemStack.new("emerald")})
    {id, client} = open(ctx, client, pid, 1)
    client = shift(client, id, 28)
    assert {%ItemStack{}} = payment(pid)
    Client.send_packet(client, :play, "container_close", Wire.varint(id))
    Client.sync(client)
    state = TestPlayer.state(pid)
    assert state.table_menu == nil and state.inventory.payments == nil
    assert state.inventory.slots == %{}
  end

  test "an effect the levels do not give disconnects", ctx do
    {client, pid} = join(ctx, %{36 => ItemStack.new("emerald")})
    {id, client} = open(ctx, client, pid, 1)
    client = shift(client, id, 28)
    choose(client, @regeneration)
    assert {_, _} = Client.await(client, :play, "disconnect")
  end
end
