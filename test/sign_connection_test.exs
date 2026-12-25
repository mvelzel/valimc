defmodule Valimc.SignConnectionTest do
  @moduledoc """
  A player at signs over the wire (VMC-051a): placing one opens its editor, the
  text comes back as block entity data, and an operator's sign runs its command
  as the player, silently.
  """
  use ExUnit.Case, async: false
  @moduletag :tcp
  alias Valimc.Blocks.BlockEntityTypes, as: Types
  alias Valimc.Blocks.Sign
  alias Valimc.Data.{Blocks, NBT}
  alias Valimc.Menus.Inventory
  alias Valimc.Player.GameMode
  alias Valimc.Protocol.{ItemStack, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.{TestBlocks, TestConn, TestPlayer, TestWait, TestWorld}
  alias Valimc.World.Region

  setup do
    ctx = TestPlayer.scope("Sign", {71_000, 1310})
    {:ok, inventory} = Inventory.creative(Inventory.new(), 36, ItemStack.new("oak_sign", 2))

    player =
      Map.merge(ctx.pose, %{
        game_mode: GameMode.new(:survival),
        abilities: Valimc.Player.Abilities.for_mode(:survival)
      })

    TestPlayer.save(ctx, player, inventory)
    ground = {floor(ctx.pose.x), 63, floor(ctx.pose.z) + 2}
    Map.merge(ctx, %{ground: ground})
  end

  defp click(client, {x, y, z}, face, sequence) do
    Client.send_packet(client, :play, "use_item_on", [
      Wire.varint(0),
      Wire.position({x, y, z}),
      <<face, 0.5::float-32, if(face == 1, do: 1.0, else: 0.5)::float-32, 0.5::float-32, 0, 0>>,
      Wire.varint(sequence)
    ])
  end

  test "a placed sign is written on and an operator's sign runs its command", ctx do
    {x, y, z} = ctx.ground
    at = {x, y + 1, z}
    {client, pid} = TestPlayer.login(ctx)
    :ok = TestBlocks.set(ctx.ground, Blocks.default_state("stone"))
    :ok = TestBlocks.set(at, 0)

    click(client, ctx.ground, 1, 1)
    {body, client} = Client.await(client, :play, "open_sign_editor")
    assert {^at, <<1>>} = Wire.take_position(body)
    assert Sign.sign?(TestBlocks.get(at))
    assert %{count: 1} = Inventory.get(TestConn.state(pid).inventory, 36)

    lines = ["§lHello", "", "wörld", ""]

    Client.send_packet(client, :play, "sign_update", [
      Wire.position(at),
      Enum.map(lines, &Wire.string/1),
      <<1>>
    ])

    {body, client} = Client.await(client, :play, "block_entity_data")
    {^at, rest} = Wire.take_position(body)
    {type, nbt} = Wire.take_varint(rest)
    assert Types.type_name(type) == "minecraft:sign"
    {:ok, tag} = NBT.decode(nbt)
    written = for line <- ["Hello", "", "wörld", ""], do: {:string, line}
    assert Sign.read(tag).front.messages == written

    # The same sign as an operator would make it: its first line gives a level.
    command = %{
      "text" => {:string, "level"},
      "click_event" =>
        {:compound,
         %{
           "action" => {:string, "run_command"},
           "command" => {:string, "/experience add @s 3 levels"}
         }}
    }

    side = Sign.edited(Sign.blank().front, ["", "", "", ""])
    [_ | rest] = side.messages

    # Its second line opens a dialog (VMC-054b).
    dialog = %{"type" => {:string, "notice"}, "title" => {:string, "Read me"}}
    event = %{"action" => {:string, "show_dialog"}, "dialog" => {:compound, dialog}}
    shown = {:compound, %{"text" => {:string, "?"}, "click_event" => {:compound, event}}}
    side = %{side | messages: [{:compound, command}, shown | tl(rest)], filtered: side.filtered}
    sign = %{Sign.blank() | front: side, op: true, waxed: true}
    {:ok, nbt} = Valimc.World.BlockEntities.encode_nbt(Sign.write(sign, at, TestBlocks.get(at)))
    {:ok, owner} = TestWorld.existing_owner(ctx.key)
    {:ok, :applied} = Region.put_block_entities(owner, %{at => {type, nbt}})

    # The player stands north of the sign, which faces them (they placed it).
    click(client, at, 2, 2)
    TestWait.until(fn -> TestConn.state(pid).player.progression.experience.level == 3 end)
    {<<0, dialog::binary>>, client} = Client.await(client, :play, "show_dialog")

    assert {:ok, {:compound, %{"type" => {:string, "minecraft:notice"}}}} = NBT.decode(dialog)
    # A button's `custom` action is the client's word, which nobody asked for.
    Client.send_packet(client, :play, "custom_click_action", [Wire.string("a:b"), <<1, 0>>])
    # A waxed sign takes the use: the second sign stays in hand.
    assert %{count: 1} = Inventory.get(TestConn.state(pid).inventory, 36)
    Client.barrier(client)

    # Text for a sign whose editor is not open changes nothing; a malformed
    # packet ends the connection.
    Client.send_packet(client, :play, "sign_update", <<0>>)
    TestWait.until(fn -> not Process.alive?(pid) end)
  end
end
