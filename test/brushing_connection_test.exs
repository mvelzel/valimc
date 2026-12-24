defmodule Valimc.BrushingConnectionTest do
  @moduledoc """
  A brush over the wire (VMC-034t): one player brushes suspicious gravel out,
  another sees its arm and hears it, and both see the block open and its find
  come out; looking away puts the brush down.
  """
  use ExUnit.Case, async: false
  @moduletag :tcp
  alias Valimc.Data.Blocks
  alias Valimc.Menus.Inventory
  alias Valimc.Protocol.{ItemData, ItemStack, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.{TestPlayer, TestScope, TestWait, TestWorld}
  alias Valimc.World.{BlockEntities, Region}

  setup do
    ctx = TestPlayer.scope("Digger", {163_000, 2105}, survival: {2, false})
    TestScope.isolate([ctx.key], item_simulation: true)
    TestPlayer.save(ctx, survivor(ctx), %Inventory{slots: %{36 => ItemStack.new("brush")}})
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
    other = TestPlayer.scope("Watcher", {163_000, 2105}, survival: {2, false})
    Application.put_env(:valimc, :world_path, ctx.base)
    other = %{other | base: ctx.base, path: Valimc.Player.Storage.path(ctx.base, other.uuid)}
    TestPlayer.save(other, survivor(ctx), Inventory.new())
    other
  end

  defp look(client, pitch) do
    Client.send_packet(client, :play, "move_player_rot", <<0.0::float-32, pitch::float-32, 1>>)
    client
  end

  defp use_brush(client, {x, y, z}, sequence) do
    Client.send_packet(client, :play, "use_item_on", [
      Wire.varint(0),
      Wire.position({x, y, z}),
      Wire.varint(1),
      <<0.5::float-32, 1.0::float-32, 0.5::float-32, 0, 0>>,
      Wire.varint(sequence)
    ])
  end

  # The packets until one named `name`, `[{name, body}]`, that one last.
  defp until(client, name, seen \\ []) do
    {id, body, client} = Client.read(client)
    packet = Valimc.Protocol.Data.name(:play, :clientbound, id)
    client = Client.auto_reply(client, :play, packet, body)
    seen = [{packet, body} | seen]
    if packet == name, do: {Enum.reverse(seen), client}, else: until(client, name, seen)
  end

  test "one brushes gravel out, another hears and sees it", ctx do
    {client, pid} = TestPlayer.login(ctx)
    {watcher, _} = TestPlayer.login(another(ctx))
    {x, z} = {floor(ctx.pose.x), floor(ctx.pose.z)}
    at = {x, 63, z}
    gravel = &Blocks.state("suspicious_gravel", %{"dusted" => &1})
    :ok = Valimc.TestBlocks.set({x, 62, z}, Blocks.default_state("stone"))
    :ok = Valimc.TestBlocks.set(at, gravel.("0"))
    {:ok, owner} = TestWorld.owner(ctx.key)
    emerald = ItemData.tag(ItemStack.new("emerald"))
    {:ok, nbt} = BlockEntities.encode_nbt({:compound, %{"item" => emerald}})
    type = Valimc.Blocks.Brushable.type_id()
    {:ok, :applied} = Region.put_block_entities(owner, %{at => {type, nbt}})

    # A brush put down by looking away.
    look(client, 90.0)
    use_brush(client, at, 1)
    TestWait.until(fn -> TestPlayer.state(pid).active_use end)
    look(client, -90.0)

    TestWait.until(fn ->
      TestPlayer.tick(pid)
      TestPlayer.state(pid).active_use == nil
    end)

    client = client |> look(90.0) |> Client.barrier()
    use_brush(client, at, 2)

    TestWait.until(fn ->
      TestPlayer.tick(pid)
      Process.sleep(20)
      Valimc.TestBlocks.get(at) == Blocks.default_state("gravel")
    end)

    for {session, sounds?} <- [{client, false}, {watcher, true}] do
      {seen, _} = until(session, "level_event")
      {_, event} = List.last(seen)
      assert <<3008::32, _position::64, state::32, 0>> = event
      assert state == gravel.("3")
      heard = for {"sound", body} <- seen, body =~ "item.brush.brushing.gravel", do: body
      assert if(sounds?, do: length(heard) >= 9, else: heard == [])
      # The find shows on the side brushed as it comes out.
      shown = for {"block_entity_data", body} <- seen, body =~ "hit_direction", do: body
      assert length(shown) == 3 and Enum.all?(shown, &(&1 =~ "minecraft:emerald"))
    end

    TestWait.until(fn ->
      match?(
        %{components: %{"minecraft:damage" => 1}},
        TestPlayer.state(pid).inventory.slots[36]
      )
    end)
  end
end
