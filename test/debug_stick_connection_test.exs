defmodule Valimc.DebugStickConnectionTest do
  @moduledoc "The debug stick, and what F3+I asks for, over the wire (VMC-054d)."
  use ExUnit.Case, async: false
  @moduletag :tcp
  alias Valimc.Data.{BlockChange, Blocks, NBT}
  alias Valimc.Menus.Inventory
  alias Valimc.Player.GameMode
  alias Valimc.Protocol.{ItemStack, ItemTypes, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.{TestBlocks, TestConn, TestPlayer, TestWait}

  @state "minecraft:debug_stick_state"

  setup do
    ctx = TestPlayer.scope("Stick", {76_000, 1410})
    {:ok, inventory} = Inventory.creative(Inventory.new(), 36, ItemStack.new("debug_stick"))

    player =
      Map.merge(ctx.pose, %{
        game_mode: GameMode.new(:creative),
        abilities: Valimc.Player.Abilities.for_mode(:creative)
      })

    inventory = %{inventory | infinite_materials: true}
    TestPlayer.save(ctx, player, inventory)
    {x, z} = {floor(ctx.pose.x), floor(ctx.pose.z)}

    Map.merge(ctx, %{fence: {x, 64, z + 2}, beside: {x + 1, 64, z + 2}, chest: {x - 1, 64, z + 2}})
  end

  defp block(at), do: Valimc.World.View.block(Valimc.World.View.new(), at)

  defp put(at, state, held) do
    :ok = TestBlocks.set(at, state)
    TestWait.until(fn -> block(at) == held end)
  end

  defp hit(client, position, sequence),
    do:
      Client.send_packet(client, :play, "player_action", [
        Wire.varint(ItemTypes.action_id("start_destroy_block")),
        Wire.position(position),
        <<1>>,
        Wire.varint(sequence)
      ])

  defp use_on(client, position, sequence),
    do:
      Client.send_packet(client, :play, "use_item_on", [
        <<0>>,
        Wire.position(position),
        <<1, 0.5::float-32, 1.0::float-32, 0.5::float-32, 0, 0>>,
        Wire.varint(sequence)
      ])

  defp overlay(client, key) do
    {body, client} = Client.await(client, :play, "system_chat")
    if :binary.last(body) == 1 and body =~ key, do: client, else: overlay(client, key)
  end

  test "a hit selects a block's next property, a use gives it its next value, alone", ctx do
    {client, pid} = TestPlayer.login(ctx)
    fence = Blocks.default_state("oak_fence")
    joined = BlockChange.changed(fence, %{"east" => "true"})
    beside = BlockChange.changed(fence, %{"west" => "true"})
    put(ctx.fence, fence, fence)
    put(ctx.beside, fence, beside)
    TestWait.until(fn -> block(ctx.fence) == joined end)

    # The first property without one selected: `east`.
    client = client |> use_on(ctx.fence, 1) |> overlay("debug_stick.update")
    TestWait.until(fn -> block(ctx.fence) == fence end)
    assert block(ctx.beside) == beside

    client = client |> hit(ctx.fence, 2) |> overlay("debug_stick.select")
    client = client |> hit(ctx.fence, 3) |> overlay("debug_stick.select")
    stick = Inventory.get(TestConn.state(pid).inventory, 36)
    assert stick.components[@state] == [{"minecraft:oak_fence", "north"}]
    assert block(ctx.fence) == fence

    # Sneaking goes back: to the property before.
    client = Client.send_packet(client, :play, "player_input", <<32>>)
    client = client |> hit(ctx.fence, 4) |> overlay("debug_stick.select")
    stick = Inventory.get(TestConn.state(pid).inventory, 36)
    assert stick.components[@state] == [{"minecraft:oak_fence", "east"}]

    # In survival it neither changes nor breaks a block.
    client = Client.send_packet(client, :play, "chat_command", Wire.string("gamemode survival"))
    TestWait.until(fn -> TestConn.state(pid).player.game_mode.current == :survival end)
    client = client |> use_on(ctx.fence, 5) |> hit(ctx.fence, 6) |> Client.sync()
    assert block(ctx.fence) == fence
    Client.close(client)
  end

  defp asked(client, name, id, target) do
    client = Client.send_packet(client, :play, name, [Wire.varint(id), target])
    {body, client} = Client.await(client, :play, "tag_query")
    {^id, tag} = Wire.take_varint(body)
    {:ok, tag} = NBT.decode(tag)
    {tag, client}
  end

  test "an operator is told the data of a block and an entity, another nobody", ctx do
    {client, pid} = TestPlayer.login(ctx)
    chest = Blocks.default_state("chest")
    put(ctx.chest, chest, chest)

    named = "data merge block #{ctx.chest |> Tuple.to_list() |> Enum.join(" ")} {CustomName:Mine}"
    client = Client.send_packet(client, :play, "chat_command", Wire.string(named))
    {body, client} = Client.await(client, :play, "system_chat")
    assert body =~ "commands.data.block.modified"

    {tag, client} = asked(client, "block_entity_tag_query", 5, Wire.position(ctx.chest))
    assert {:compound, %{"CustomName" => _} = fields} = tag
    refute Enum.any?(~w(id x y z), &is_map_key(fields, &1))
    {tag, client} = asked(client, "block_entity_tag_query", 6, Wire.position(ctx.fence))
    assert tag == {:end, nil}

    own = TestConn.state(pid).player.entity_id
    {tag, client} = asked(client, "entity_tag_query", 7, Wire.varint(own))
    assert {:compound, %{"Pos" => _, "Inventory" => _} = fields} = tag
    refute is_map_key(fields, "SelectedItem")

    # Who is no gamemaster gets no answer; the next answer is another's.
    level = Application.get_env(:valimc, :operator_level)
    on_exit(fn -> Application.put_env(:valimc, :operator_level, level) end)
    Application.put_env(:valimc, :operator_level, 1)
    question = [Wire.varint(8), Wire.varint(own)]
    client = Client.send_packet(client, :play, "entity_tag_query", question)
    client = Client.sync(client)
    Application.put_env(:valimc, :operator_level, level)
    {_, client} = asked(client, "entity_tag_query", 9, Wire.varint(own))
    Client.close(client)
  end
end
