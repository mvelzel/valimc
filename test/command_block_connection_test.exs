defmodule Valimc.CommandBlockConnectionTest do
  @moduledoc """
  An operator at a command block over the wire (VMC-053r2): using one opens its
  screen, what the screen sends is kept and answered, and its command reaches
  the player.
  """
  use ExUnit.Case, async: false
  @moduletag :tcp
  alias Valimc.Blocks.BlockEntityTypes, as: Types
  alias Valimc.Data.{Blocks, NBT}
  alias Valimc.Menus.Inventory
  alias Valimc.Player.GameMode
  alias Valimc.Protocol.Wire
  alias Valimc.TestClient, as: Client
  alias Valimc.{TestBlocks, TestConn, TestPlayer, TestWait}

  defp enter(mode) do
    ctx = TestPlayer.scope("Command", {74_000, 1330})

    player =
      Map.merge(ctx.pose, %{
        game_mode: GameMode.new(mode),
        abilities: Valimc.Player.Abilities.for_mode(mode)
      })

    TestPlayer.save(ctx, player, Inventory.new())
    at = {floor(ctx.pose.x), 64, floor(ctx.pose.z) + 2}
    {client, pid} = TestPlayer.login(ctx)
    :ok = TestBlocks.set(at, Blocks.state("command_block", %{"facing" => "up"}))
    %{client: client, pid: pid, at: at}
  end

  defp click(client, at) do
    Client.send_packet(client, :play, "use_item_on", [
      Wire.varint(0),
      Wire.position(at),
      <<2, 0.5::float-32, 0.5::float-32, 0.0::float-32, 0, 0>>,
      Wire.varint(1)
    ])
  end

  # Tracked and always active, as an impulse block.
  defp set(client, {x, y, z}, command) do
    Client.send_packet(client, :play, "set_command_block", [
      <<x::signed-26, z::signed-26, y::signed-12>>,
      Wire.string(command),
      Wire.varint(2),
      <<5>>
    ])
  end

  defp chat(client, key) do
    {body, client} = Client.await(client, :play, "system_chat")
    if IO.iodata_to_binary(body) =~ key, do: client, else: chat(client, key)
  end

  # What the block's screen shows once its command ran: the block hears how it
  # went after the player does.
  defp ran(client, at, tries \\ 200) do
    click(client, at)
    {body, client} = Client.await(client, :play, "block_entity_data")
    {^at, rest} = Wire.take_position(body)
    {_, nbt} = Wire.take_varint(rest)
    {:ok, {:compound, shown}} = NBT.decode(nbt)

    if shown["SuccessCount"] == {:int, 0} and tries > 0 do
      Process.sleep(20)
      ran(client, at, tries - 1)
    else
      shown
    end
  end

  test "an operator writes a command that runs" do
    %{client: client, pid: pid, at: at} = enter(:creative)
    click(client, at)
    {body, client} = Client.await(client, :play, "block_entity_data")
    assert {^at, rest} = Wire.take_position(body)
    {type, nbt} = Wire.take_varint(rest)
    assert Types.type_name(type) == "minecraft:command_block"
    assert {:ok, {:compound, %{"Command" => {:string, ""}}}} = NBT.decode(nbt)

    set(client, at, "/experience add @p 3 levels")
    client = chat(client, "advMode.setCommand.success")
    TestWait.until(fn -> TestConn.state(pid).player.progression.experience.level == 3 end)

    shown = ran(client, at)
    assert {:string, "/experience add @p 3 levels"} = shown["Command"]
    assert {:int, 1} = shown["SuccessCount"]
    assert shown["LastOutput"] != nil
  end

  test "anyone else is told no, and the block keeps what it holds" do
    %{client: client, pid: pid, at: at} = enter(:survival)
    set(client, at, "/experience add @p 3 levels")
    client = chat(client, "advMode.notAllowed")
    Client.barrier(client)
    assert TestConn.state(pid).player.progression.experience.level == 0
    # A malformed packet ends the connection.
    Client.send_packet(client, :play, "set_command_block", <<0>>)
    TestWait.until(fn -> not Process.alive?(pid) end)
  end
end
