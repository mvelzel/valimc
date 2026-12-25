defmodule Valimc.PlayerSizeConnectionTest do
  @moduledoc "A player's `scale` in play, and a knowledge book it uses (VMC-053r5)."
  use ExUnit.Case, async: false
  @moduletag :tcp
  alias Valimc.Living.{Attributes, PlayerBody}
  alias Valimc.Menus.Inventory
  alias Valimc.Player.{GameMode, RecipeBook}
  alias Valimc.Protocol.{ItemStack, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.{TestConn, TestPlayer, TestWait}

  @lodestone "minecraft:lodestone"

  defp book(recipes),
    do: %{ItemStack.new("knowledge_book") | components: %{"minecraft:recipes" => recipes}}

  setup do
    ctx = TestPlayer.scope("Size", {74_000, 1410})
    unknown = book([@lodestone, "a:none"])

    inventory =
      for {slot, stack} <- [{36, unknown}, {37, book([@lodestone])}], reduce: Inventory.new() do
        inventory ->
          {:ok, inventory} = Inventory.creative(inventory, slot, stack)
          inventory
      end

    player =
      Map.merge(ctx.pose, %{
        game_mode: GameMode.new(:survival),
        abilities: Valimc.Player.Abilities.for_mode(:survival)
      })

    TestPlayer.save(ctx, player, inventory)
    ctx
  end

  defp player(pid), do: TestConn.state(pid).player

  defp command(client, input, key) do
    client = Client.send_packet(client, :play, "chat_command", Wire.string(input))
    {body, client} = Client.await(client, :play, "system_chat")
    assert body =~ key, "#{input}: #{inspect(body)}"
    client
  end

  test "its size changes its body and eyes, not its reach, and is told and kept", ctx do
    {client, pid} = TestPlayer.login(ctx)
    before = player(pid)
    reach = Valimc.Living.Interaction.block_range(:survival)
    client = command(client, "attribute @s scale base set 3", "base_value.set.success")
    large = player(pid)

    {:ok, %{box: {x0, y0, _, x1, y1, _}, eye: {_, eye, _}}} = PlayerBody.geometry(large)
    assert_in_delta x1 - x0, 1.8, 1.0e-5
    assert_in_delta y1 - y0, 5.4, 1.0e-5
    assert_in_delta eye - y0, 4.86, 1.0e-5
    assert Valimc.Living.Interaction.block_range(:survival) == reach
    assert {:ok, %{"height" => height}} = PlayerBody.dimensions(large, :sleeping)
    assert height == elem(PlayerBody.dimensions(before, :sleeping), 1)["height"]

    # The kernel takes the largest body too, resting and moving.
    client = command(client, "attribute @s scale base set 16", "base_value.set.success")
    client = Client.sync(client)
    key = {large.entity_id, Attributes.fetch("scale")["id"]}
    assert client.attributes[key] == {16.0, []}
    assert {:ok, %{pose: _}} = Valimc.Player.PoseQuery.run(player(pid))
    %{x: x, y: y, z: z} = player(pid)

    client =
      Client.send_packet(client, :play, "move_player_pos", <<
        x + 0.2::float-64,
        y::float-64,
        z::float-64,
        1
      >>)

    client = Client.sync(client)
    assert_in_delta player(pid).x, x + 0.2, 1.0e-9
    Client.close(client)

    TestWait.until(fn ->
      not Process.alive?(pid) or Valimc.Player.PlayerList.get(pid) == :error
    end)

    {client, pid} = TestPlayer.login(ctx)
    assert PlayerBody.scale(player(pid)) == 16.0
    Client.close(client)
  end

  test "a knowledge book teaches what it holds, all or nothing, and is used up", ctx do
    {client, pid} = TestPlayer.login(ctx)
    client = Client.send_packet(client, :play, "player_loaded", [])
    use = [<<0>>, Wire.varint(1), <<0.0::float-32, 0.0::float-32>>]
    client = Client.send_packet(client, :play, "use_item", use)
    TestWait.until(fn -> Inventory.get(TestConn.state(pid).inventory, 36) == nil end)
    refute MapSet.member?(RecipeBook.known(TestConn.state(pid)), @lodestone)

    client = Client.send_packet(client, :play, "set_carried_item", <<1::16>>)
    client = Client.send_packet(client, :play, "use_item", use)
    TestWait.until(fn -> Inventory.get(TestConn.state(pid).inventory, 37) == nil end)
    assert MapSet.member?(RecipeBook.known(TestConn.state(pid)), @lodestone)
    Client.close(client)
  end
end
