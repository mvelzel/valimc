defmodule Valimc.StonecutterConnectionTest do
  @moduledoc """
  A stonecutter over a connection (VMC-034p): the recipes a joining client gets,
  the screen, a recipe chosen and cut, what that counts for, and the stone left
  in the slot, saved and given back. What clicks do is the stage `stonecutter`'s.
  """
  use ExUnit.Case, async: false
  @moduletag :tcp
  alias Valimc.Menus.{Inventory, Recipes}
  alias Valimc.Player.{RecipeBook, Statistics}
  alias Valimc.Protocol.{Data, ItemStack, ItemTypes, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.TestPlayer

  setup do
    TestPlayer.scope("Cutter", {157_000, 1213})
  end

  defp click(client, slot, action) do
    Client.send_packet(client, :play, "container_click", [
      Wire.varint(client.inventory.container),
      <<0, slot::signed-16, 0>>,
      Wire.varint(ItemTypes.input_id(action)),
      <<0, 0>>
    ])
  end

  defp shown(client, wanted) do
    {body, client} = Client.await(client, :play, "container_set_content")
    client = Client.auto_reply(client, :play, "container_set_content", body)
    if wanted.(&stack(client, &1)), do: client, else: shown(client, wanted)
  end

  defp stack(client, slot) do
    with %{item_id: item, count: count} <- Enum.at(client.inventory.items, slot),
         do: {ItemTypes.item(item)["name"], count}
  end

  test "a stone is chosen for, cut and given back", ctx do
    survival = %{
      game_mode: Valimc.Player.GameMode.new(:survival),
      abilities: Valimc.Player.Abilities.for_mode(:survival)
    }

    slots = %{36 => ItemStack.new("stone", 5), 9 => ItemStack.new("dirt", 3)}
    TestPlayer.save(ctx, Map.merge(ctx.pose, survival), %Inventory{slots: slots})
    position = {floor(ctx.pose.x), 64, floor(ctx.pose.z) + 3}
    :ok = Valimc.TestBlocks.set(position, Data.item_block(Data.item("stonecutter")))

    {_, joining} = ctx.name |> Client.begin_login() |> Client.configure_session(ctx.name)
    Client.send_packet(joining, :configuration, "finish_configuration", <<>>)
    {recipes, joining} = Client.await(joining, :play, "update_recipes")
    assert {_, ^recipes} = Recipes.packet()
    Client.close(joining)

    {client, pid} = TestPlayer.login(ctx)

    Client.send_packet(client, :play, "use_item_on", [
      Wire.varint(0),
      Wire.position(position),
      <<1, 0.5::float-32, 0.5::float-32, 0.5::float-32, 0, 0, 1>>
    ])

    {<<id, type, _title::binary>>, client} = Client.await(client, :play, "open_screen")
    assert type == Valimc.Menus.Menu.type_id("stonecutter")
    # Dirt stays out, stone goes in; nothing is chosen for it yet.
    client = client |> shown(&(&1.(29) != nil)) |> click(2, "quick_move")
    client = client |> shown(&(&1.(30) != nil)) |> click(29, "quick_move")
    client = shown(client, &(&1.(0) != nil))
    assert stack(client, 0) == {"minecraft:stone", 5} and stack(client, 1) == nil

    recipes = Recipes.stonecutting(Data.item("stone"))
    slab = Enum.find_index(recipes, &(&1.name == "minecraft:stone_slab_from_stone_stonecutting"))
    Client.send_packet(client, :play, "container_button_click", <<id, slab>>)
    client = client |> shown(&(&1.(1) != nil)) |> click(1, "pickup")
    {sound, client} = Client.await(client, :play, "sound")
    assert sound =~ "ui.stonecutter.take_result"
    client = shown(client, &(&1.(0) == {"minecraft:stone", 4}))
    assert client.inventory.carried.count == 2

    TestPlayer.tick(pid)
    state = TestPlayer.state(pid)
    assert Statistics.get(state, {:crafted, Data.item("stone_slab")}) == 2
    assert Statistics.get(state, :interact_with_stonecutter) == 1
    assert Enum.at(recipes, slab).name in RecipeBook.known(state)

    # The player's file holds the stone in the slot; closing gives it back.
    stone = ItemStack.new("stone", 4)
    saved = TestPlayer.saved(ctx, pid, &(&1.inventory.payments == {stone}))
    assert saved.inventory.carried == ItemStack.new("stone_slab", 2)
    Client.send_packet(client, :play, "container_close", <<id>>)
    client = Client.sync(client)
    inventory = TestPlayer.state(pid).inventory
    assert inventory.payments == nil and stone in Map.values(inventory.slots)
    Client.close(client)
  end
end
