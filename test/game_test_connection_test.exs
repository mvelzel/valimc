defmodule Valimc.GameTestConnectionTest do
  @moduledoc """
  Test blocks and test instance blocks over the wire (VMC-053r7): what their screens send
  is kept and done for an operator in creative mode, and passed over from anyone else. What
  runs of tests do and say is stage `command_scripts`.
  """
  use ExUnit.Case, async: false
  @moduletag :tcp
  @moduletag :capture_log
  alias Valimc.Commands.Datapacks
  alias Valimc.Data.{Blocks, Tags}
  alias Valimc.Menus.Inventory
  alias Valimc.Player.GameMode
  alias Valimc.Protocol.Wire
  alias Valimc.TestClient, as: Client
  alias Valimc.{TestBlocks, TestPlayer, TestWait}
  alias Valimc.World.TagSwap
  alias Valimc.Worldgen.OwnTemplates

  @accept 3
  @query 1
  @set 2
  @reset 3
  @save 4
  @run 6

  setup do
    ctx = TestPlayer.scope("Tested", {77_000, 1360})
    file = Path.join(ctx.base, "datapacks/t/data/t/test_instance/near.json")
    File.mkdir_p!(Path.dirname(file))

    File.write!(file, """
    {"type": "block_based", "environment": "default", "structure": "t:near", "max_ticks": 20}
    """)

    File.write!(Path.join(ctx.base, "datapacks/t/pack.mcmeta"), """
    {"pack": {"description": "t", "min_format": 121, "max_format": 121}}
    """)

    # What a start does with them.
    swap = &TagSwap.commit(TagSwap.prepare(&1), fn -> :ok end)
    swap.(Datapacks.tags_at_start!(ctx.base))

    on_exit(fn ->
      swap.(Tags.vanilla())
      OwnTemplates.forget("t:near")
    end)

    ctx
  end

  # It looks at what stands behind the block at `at`, one higher.
  defp enter(ctx, mode) do
    player =
      Map.merge(ctx.pose, %{
        yaw: 0.0,
        pitch: 2.3,
        game_mode: GameMode.new(mode),
        abilities: Valimc.Player.Abilities.for_mode(mode)
      })

    TestPlayer.save(ctx, player, Inventory.new())
    {client, pid} = TestPlayer.login(ctx)
    {client, pid, {floor(ctx.pose.x), 64, floor(ctx.pose.z) + 2}}
  end

  defp press(client, at, action, test, {x, y, z} \\ {2, 1, 1}) do
    Client.send_packet(client, :play, "test_instance_block_action", [
      Wire.position(at),
      Wire.varint(action),
      if(test, do: [<<1>>, Wire.string(test)], else: <<0>>),
      Wire.varint(x),
      Wire.varint(y),
      Wire.varint(z),
      # No turn, with its entities, cleared and without an error.
      <<0, 0, 0, 0>>
    ])

    client
  end

  defp said(client, text) do
    {body, client} = Client.await(client, :play, "system_chat")
    if IO.iodata_to_binary(body) =~ text, do: client, else: said(client, text)
  end

  defp data(at) do
    {:ok, %{^at => {:compound, fields}}} = Valimc.World.BoxEdit.data(:overworld, [at])
    fields
  end

  test "an operator builds a test, saves it, runs it and asks where something is", ctx do
    {client, _pid, {x, y, z} = at} = enter(ctx, :creative)
    {start, accept} = {{x, y + 1, z + 1}, {x + 1, y + 1, z + 1}}
    :ok = TestBlocks.set(at, Blocks.default_state("test_instance_block"))
    for at <- [start, accept], do: :ok = TestBlocks.set(at, Blocks.default_state("test_block"))

    Client.send_packet(client, :play, "set_test_block", [
      Wire.position(accept),
      Wire.varint(@accept),
      Wire.string("done")
    ])

    client = press(client, at, @set, "t:near")

    TestWait.until(fn ->
      match?({:compound, %{"test" => {:string, "t:near"}}}, data(at)["data"])
    end)

    assert {:compound, %{"size" => size}} = data(at)["data"]
    assert size == {:int_array, <<2::32, 1::32, 1::32>>}
    assert TestBlocks.get(accept) == Blocks.state("test_block", %{"mode" => "accept"})
    assert data(accept)["message"] == {:string, "done"}

    # Its structure is not there yet.
    client = said(press(client, at, @run, "t:near"), "no_test_structure")
    client = press(client, at, @save, "t:near")
    TestWait.until(fn -> match?(%{size: {2, 1, 1}}, OwnTemplates.get("t:near")) end)

    client = press(client, at, @query, "t:near")
    {body, client} = Client.await(client, :play, "test_instance_block_status")
    body = IO.iodata_to_binary(body)
    assert body =~ "test_instance.type.block_based"
    assert String.ends_with?(body, <<1, 2, 1, 1>>)
    client = press(client, at, @query, "t:nothing")
    {body, client} = Client.await(client, :play, "test_instance_block_status")
    assert IO.iodata_to_binary(body) =~ "description.no_test"

    client = said(press(client, at, @run, "t:near"), "test_instance_block.starting")
    client = said(client, "t:near passed! (")
    TestWait.until(fn -> data(start)["powered"] == {:byte, 1} end)
    {:compound, %{"status" => status}} = data(at)["data"]
    assert status == {:string, "finished"}
    client = said(press(client, at, @reset, "t:near"), "test_instance_block.reset_success")
    TestWait.until(fn -> data(start)["powered"] == {:byte, 0} end)

    Client.send_packet(client, :play, "chat_command", Wire.string("test pos here"))
    client = said(client, "final BlockPos here = new BlockPos(0, 0, 0);")
    {body, _client} = Client.await(client, :play, "game_test_highlight_pos")
    assert IO.iodata_to_binary(body) == Wire.position(start) <> Wire.position({0, 0, 0})
  end

  test "who may not use operator blocks is passed over", ctx do
    {client, pid, at} = enter(ctx, :survival)
    :ok = TestBlocks.set(at, Blocks.default_state("test_instance_block"))
    before = data(at)
    client = press(client, at, @set, "t:near")
    Client.barrier(client)
    assert data(at) == before
    # A malformed packet ends the connection.
    Client.send_packet(client, :play, "test_instance_block_action", <<0>>)
    TestWait.until(fn -> not Process.alive?(pid) end)
  end
end
