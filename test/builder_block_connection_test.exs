defmodule Valimc.BuilderBlockConnectionTest do
  @moduledoc """
  Structure blocks and jigsaw blocks over the wire (VMC-054c): what their screens
  send is kept, shown and done for an operator in creative mode, and passed over
  from anyone else.
  """
  use ExUnit.Case, async: false
  @moduletag :tcp
  alias Valimc.Blocks.BlockEntityTypes, as: Types
  alias Valimc.Data.{Blocks, NBT}
  alias Valimc.Menus.Inventory
  alias Valimc.Player.GameMode
  alias Valimc.Protocol.Wire
  alias Valimc.TestClient, as: Client
  alias Valimc.{TestBlocks, TestPlayer, TestWait}

  @save 1
  @load 2
  @detect 3

  defp enter(mode, items \\ %{}) do
    ctx = TestPlayer.scope("Builder", {74_000, 1360})

    player =
      Map.merge(ctx.pose, %{
        game_mode: GameMode.new(mode),
        abilities: Valimc.Player.Abilities.for_mode(mode)
      })

    TestPlayer.save(ctx, player, %{Inventory.new() | slots: items})
    at = {floor(ctx.pose.x), 64, floor(ctx.pose.z) + 2}
    {client, pid} = TestPlayer.login(ctx)
    %{client: client, pid: pid, at: at}
  end

  defp position({x, y, z}), do: <<x::signed-26, z::signed-26, y::signed-12>>

  # A box of three by three by three, `offset` from the block.
  defp structure(client, at, action, mode, name, {x, y, z}, side \\ 3) do
    Client.send_packet(client, :play, "set_structure_block", [
      position(at),
      Wire.varint(action),
      Wire.varint(mode),
      Wire.string(name),
      <<x::signed-8, y::signed-8, z::signed-8, side, side, side>>,
      Wire.varint(0),
      Wire.varint(0),
      Wire.string(""),
      <<1.0::float-32, 0, 1>>
    ])

    client
  end

  defp jigsaw(client, at, pool) do
    Client.send_packet(client, :play, "set_jigsaw_block", [
      position(at),
      Wire.string("minecraft:mine"),
      Wire.string("minecraft:bottom"),
      Wire.string(pool),
      Wire.string("minecraft:stone"),
      Wire.string("aligned"),
      Wire.varint(1),
      Wire.varint(2)
    ])

    client
  end

  defp said(client, key) do
    {body, client} = Client.await(client, :play, "system_chat")
    if IO.iodata_to_binary(body) =~ key, do: client, else: said(client, key)
  end

  defp shown(client, at) do
    {body, client} = Client.await(client, :play, "block_entity_data")

    case Wire.take_position(body) do
      {^at, rest} ->
        {type, nbt} = Wire.take_varint(rest)
        {:ok, {:compound, fields}} = NBT.decode(nbt)
        {Types.type_name(type), fields, client}

      _ ->
        shown(client, at)
    end
  end

  test "an operator saves a box and loads it elsewhere" do
    %{client: client, at: {x, y, z} = at} = enter(:creative)
    :ok = TestBlocks.set(at, Blocks.default_state("structure_block"))
    gold = Blocks.default_state("gold_block")
    :ok = TestBlocks.set({x + 2, y + 1, z + 1}, gold)
    name = "test:connection/#{System.unique_integer([:positive])}"

    client = said(structure(client, at, @save, 0, "No Name", {1, 0, 0}), "invalid_structure_name")

    client = structure(client, at, @save, 0, name, {1, 0, 0})
    {"minecraft:structure_block", fields, client} = shown(client, at)
    assert fields["name"] == {:string, name}
    assert fields["mode"] == {:string, "SAVE"}
    assert fields["sizeX"] == {:int, 3}
    assert TestBlocks.get(at) == Blocks.state("structure_block", %{"mode" => "save"})
    client = said(client, "structure_block.save_success")

    client =
      said(structure(client, at, @detect, 0, name, {1, 0, 0}), "structure_block.size_failure")

    # The first load only takes its size.
    other = {x - 6, y, z}
    :ok = TestBlocks.set(other, Blocks.default_state("structure_block"))
    client = structure(client, other, @load, 1, name, {1, 2, 0}, 0)
    client = said(client, "structure_block.load_prepare")
    client = structure(client, other, @load, 1, name, {1, 2, 0})
    client = said(client, "structure_block.load_success")
    assert TestBlocks.get({x - 4, y + 3, z + 1}) == gold

    said(structure(client, other, @load, 1, "test:nobody", {1, 2, 0}), "load_not_found")
  end

  test "one placed knows who placed it, and keeps what its item says" do
    held = Valimc.Protocol.ItemStack.new("structure_block")

    {:ok, corner} =
      Valimc.Protocol.ItemData.stack(
        {:compound,
         %{
           "id" => {:string, "minecraft:structure_block"},
           "count" => {:int, 1},
           "components" =>
             {:compound,
              %{
                "minecraft:block_entity_data" =>
                  {:compound,
                   %{
                     "id" => {:string, "minecraft:structure_block"},
                     "mode" => {:string, "CORNER"},
                     "name" => {:string, "test:corner"}
                   }}
              }}
         }}
      )

    %{client: client, pid: pid, at: {x, y, z} = at} =
      enter(:creative, %{36 => held, 45 => corner})

    :ok = TestBlocks.set({x, y - 1, z}, Blocks.default_state("stone"))
    client = place(client, {x, y - 1, z}, 0)
    {"minecraft:structure_block", fields, client} = shown(client, at)
    assert fields["author"] == {:string, Valimc.TestConn.state(pid).player.name}
    assert fields["mode"] == {:string, "LOAD"}

    client = place(client, {x, y - 1, z + 1}, 1)
    {_, fields, _client} = shown(client, {x, y, z + 1})
    assert fields["name"] == {:string, "test:corner"}
    assert TestBlocks.get({x, y, z + 1}) == Blocks.state("structure_block", %{"mode" => "corner"})
  end

  test "test blocks are placed by hand in the mode of their item" do
    accept = %{
      Valimc.Protocol.ItemStack.new("test_block")
      | components: %{"minecraft:block_state" => %{"mode" => "accept"}}
    }

    instance = Valimc.Protocol.ItemStack.new("test_instance_block")
    %{client: client, at: {x, y, z}} = enter(:creative, %{36 => accept, 45 => instance})
    for dz <- 0..1, do: :ok = TestBlocks.set({x, y - 1, z + dz}, Blocks.default_state("stone"))

    client = place(client, {x, y - 1, z}, 0)
    {"minecraft:test_block", _fields, client} = shown(client, {x, y, z})
    assert TestBlocks.get({x, y, z}) == Blocks.state("test_block", %{"mode" => "accept"})

    client = place(client, {x, y - 1, z + 1}, 1)

    TestWait.until(fn ->
      TestBlocks.get({x, y, z + 1}) == Blocks.default_state("test_instance_block")
    end)

    # The names `/test run` offers.
    Client.send_packet(client, :play, "command_suggestion", [
      Wire.varint(7),
      Wire.string("/test run always")
    ])

    {body, _client} = Client.await(client, :play, "command_suggestions")
    assert :binary.match(body, "minecraft:always_pass") != :nomatch
  end

  # The item of `hand` on top of the block at `at`.
  defp place(client, at, hand) do
    Client.send_packet(client, :play, "use_item_on", [
      Wire.varint(hand),
      Wire.position(at),
      <<1, 0.5::float-32, 1.0::float-32, 0.5::float-32, 0, 0>>,
      Wire.varint(hand + 1)
    ])

    client
  end

  test "an operator grows a village from a jigsaw block" do
    %{client: client, at: {x, y, z} = at} = enter(:creative)
    :ok = TestBlocks.set(at, Blocks.state("jigsaw", %{"orientation" => "up_north"}))

    client = jigsaw(client, at, "minecraft:village/plains/town_centers")
    {"minecraft:jigsaw", fields, client} = shown(client, at)
    assert fields["pool"] == {:string, "minecraft:village/plains/town_centers"}
    assert fields["target"] == {:string, "minecraft:bottom"}
    assert fields["joint"] == {:string, "aligned"}
    assert fields["selection_priority"] == {:int, 1}
    assert fields["placement_priority"] == {:int, 2}

    around = for dx <- -5..5, dy <- 1..5, dz <- -5..5, do: {x + dx, y + dy, z + dz}
    before = Map.new(around, &{&1, TestBlocks.get(&1)})
    Client.send_packet(client, :play, "jigsaw_generate", [position(at), Wire.varint(1), <<0>>])
    TestWait.until(fn -> Enum.any?(around, &(TestBlocks.get(&1) != before[&1])) end)
  end

  test "who may not use operator blocks is passed over" do
    %{client: client, pid: pid, at: at} = enter(:survival)
    load = Blocks.default_state("structure_block")
    :ok = TestBlocks.set(at, load)
    client = structure(client, at, @save, 0, "test:refused", {1, 0, 0})
    Client.send_packet(client, :play, "jigsaw_generate", [position(at), Wire.varint(1), <<0>>])
    Client.barrier(client)
    assert TestBlocks.get(at) == load
    assert Valimc.Worldgen.OwnTemplates.get("test:refused") == nil
    # A malformed packet ends the connection.
    Client.send_packet(client, :play, "set_structure_block", <<0>>)
    TestWait.until(fn -> not Process.alive?(pid) end)
  end
end
