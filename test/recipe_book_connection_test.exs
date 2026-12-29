defmodule Valimc.RecipeBookConnectionTest do
  @moduledoc """
  The recipe book over a connection (VMC-033i): its settings and new recipes,
  recipes placed from it in the player's own menu, a crafting table and a
  furnace, the ghost of one without its items, and `limited_crafting`; and what
  a special recipe counts for (VMC-033j). What a placement moves is the stage
  `recipe_placement`'s, what recipes make `crafting`'s.
  """
  use ExUnit.Case, async: false
  @moduletag :tcp
  alias Valimc.Commands.{Datapacks, Source}
  alias Valimc.Menus.{Inventory, Recipes}
  alias Valimc.Player.Advancements.Progress
  alias Valimc.Player.{GameMode, RecipeBook, Statistics}
  alias Valimc.Player.State, as: PlayerState
  alias Valimc.Protocol.{Data, ItemStack, ItemTypes, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.{TestPlayer, TestWait}
  alias Valimc.World.{Containers, GameRules}

  @planks "minecraft:oak_planks"
  @sticks "minecraft:stick"
  @iron "minecraft:iron_ingot_from_smelting_raw_iron"

  setup do
    TestPlayer.scope("Book", {156_000, 1213})
  end

  defp save(ctx, slots, recipes) do
    player =
      Map.merge(ctx.pose, %{
        game_mode: GameMode.new(:survival),
        abilities: Valimc.Player.Abilities.for_mode(:survival)
      })

    kept = %{recipes: MapSet.new(recipes)}
    state = PlayerState.capture(player, %Inventory{slots: slots}, kept)
    {:ok, bytes} = PlayerState.encode(ctx.uuid, state)
    File.mkdir_p!(Path.dirname(ctx.path))
    File.write!(ctx.path, bytes)
  end

  defp target(ctx), do: {floor(ctx.pose.x), 64, floor(ctx.pose.z) + 3}

  defp number(name) do
    %{^name => {first.._//_, _}} = Recipes.table().book
    first
  end

  defp place(client, container, name, all \\ 0) do
    Client.send_packet(client, :play, "place_recipe", [
      Wire.varint(container),
      Wire.varint(number(name)),
      <<all>>
    ])
  end

  defp content(client, shown \\ fn _ -> true end) do
    {body, client} = Client.await(client, :play, "container_set_content")
    client = Client.auto_reply(client, :play, "container_set_content", body)
    {_, client} = Client.await(client, :play, "set_cursor_item")
    if shown.(client), do: client, else: content(client, shown)
  end

  defp click(client, slot, action) do
    Client.send_packet(client, :play, "container_click", [
      Wire.varint(client.inventory.container),
      <<0, slot::signed-16, 0>>,
      Wire.varint(ItemTypes.input_id(action)),
      <<0, 0>>
    ])
  end

  defp open(client, ctx) do
    Client.send_packet(client, :play, "use_item_on", [
      Wire.varint(0),
      Wire.position(target(ctx)),
      <<1, 0.5::float-32, 0.5::float-32, 0.5::float-32, 0, 0, 1>>
    ])

    {_, client} = Client.await(client, :play, "open_screen")
    content(client)
  end

  defp stack(client, slot) do
    case Enum.at(client.inventory.items, slot) do
      nil -> nil
      stack -> {stack.item_id, stack.count}
    end
  end

  defp learn(pid, names) do
    Valimc.TestConn.replace(pid, &RecipeBook.learn(&1, names))
    :ok
  end

  defp item(name, count), do: {Data.item(name), count}

  test "settings, new recipes and a placement in the own menu outlive a rejoin", ctx do
    save(ctx, %{36 => ItemStack.new("oak_log", 3)}, [@planks])
    {client, pid} = TestPlayer.login(ctx)

    Client.send_packet(client, :play, "recipe_book_change_settings", <<0, 1, 1>>)
    Client.send_packet(client, :play, "recipe_book_change_settings", <<3, 0, 1>>)

    # The logs go in whole, and the planks come out by a shift click: a new recipe.
    client = client |> place(0, @planks, 1) |> content()
    assert stack(client, 1) == item("oak_log", 3) and stack(client, 36) == nil
    assert stack(client, 0) == item("oak_planks", 4)

    # An unknown recipe and another menu's number change nothing.
    client = client |> place(0, @sticks) |> place(5, @planks) |> Client.sync()
    assert Map.keys(TestPlayer.state(pid).inventory.slots) == [1]

    client = client |> click(0, "quick_move") |> content()
    assert stack(client, 44) == item("oak_planks", 12)

    # Known without its items: the grid empties and shows the ghost.
    {name, display} = Recipes.shown(number(@planks))
    client = place(client, 0, @planks)
    {body, client} = Client.await(client, :play, "place_ghost_recipe")
    assert name == @planks and body == IO.iodata_to_binary([<<0>>, display])

    # Learned recipes are new until the client showed them.
    :ok = learn(pid, [@sticks, "minecraft:crafting_table"])
    {_, client} = Client.await(client, :play, "recipe_book_add")
    Client.send_packet(client, :play, "recipe_book_seen_recipe", Wire.varint(number(@sticks)))
    client = Client.sync(client)
    book = RecipeBook.book(TestPlayer.state(pid))
    assert "minecraft:crafting_table" in book.new and @sticks not in book.new
    assert book.settings.crafting == {true, true} and book.settings.smoker == {false, true}

    TestPlayer.checkpointed(pid)
    Client.close(client)
    TestWait.until(fn -> not Process.alive?(pid) end)

    {_, client} = ctx.name |> Client.begin_login() |> Client.configure_session(ctx.name)
    Client.send_packet(client, :configuration, "finish_configuration", <<>>)
    {settings, client} = Client.await(client, :play, "recipe_book_settings")
    assert settings == <<1, 1, 0, 0, 0, 0, 0, 1>>
    {body, client} = Client.await(client, :play, "recipe_book_add")
    entries = Recipes.entries([@planks, @sticks, "minecraft:crafting_table"])
    # Highlighted are the new ones; the whole book replaces what the client had.
    entries = for {name, _, entry} <- entries, do: [entry, if(name in book.new, do: 2, else: 0)]
    assert body == IO.iodata_to_binary([Wire.varint(length(entries)), entries, 1])
    Client.close(client)
  end

  test "a crafting table and a furnace take recipes from their books", ctx do
    slots = %{9 => ItemStack.new("oak_planks", 5), 36 => ItemStack.new("raw_iron", 9)}
    save(ctx, slots, [@sticks, @iron])
    table = Data.item_block(Data.item("crafting_table"))
    :ok = Valimc.TestBlocks.set(target(ctx), table)
    {client, pid} = TestPlayer.login(ctx)

    client = open(client, ctx)
    id = client.inventory.container
    client = client |> place(id, @sticks) |> content()
    client = client |> place(id, @sticks) |> content()
    assert stack(client, 0) == item("stick", 4) and stack(client, 10) == item("oak_planks", 1)
    # A furnace's recipe is not for this menu.
    client = client |> place(id, @iron) |> Client.sync()
    assert elem(TestPlayer.state(pid).inventory.table_inputs, 1).count == 2
    Client.send_packet(client, :play, "container_close", Wire.varint(id))
    client = content(client)

    furnace = Valimc.Blocks.CookingBlocks.default_state(:furnace)
    :ok = Valimc.TestBlocks.set(target(ctx), furnace)
    client = open(client, ctx)
    id = client.inventory.container
    client = client |> place(id, @iron, 1) |> content(&(stack(&1, 0) != nil))
    assert stack(client, 0) == item("raw_iron", 9) and stack(client, 30) == nil

    # The owner holds what left the inventory.
    {:ok, {owner, _}} = Valimc.TestWorld.existing_owner(ctx.key)
    Valimc.World.Region.flush(owner)
    %Containers{entries: entries} = Valimc.TestDisk.read(ctx.base, ctx.key, :containers)
    assert elem(entries[target(ctx)].cooking.slots, 0) == ItemStack.new("raw_iron", 9)
    refute Map.has_key?(TestPlayer.state(pid).inventory.slots, 36)
  end

  test "a pot of four sherds counts as crafted and reaches its advancement", ctx do
    save(ctx, %{}, [])
    :ok = Valimc.TestBlocks.set(target(ctx), Data.item_block(Data.item("crafting_table")))
    {client, pid} = TestPlayer.login(ctx)
    client = open(client, ctx)

    sherds =
      ~w(angler_pottery_sherd archer_pottery_sherd arms_up_pottery_sherd prize_pottery_sherd)

    cells =
      for {name, cell} <- Enum.zip(sherds, [1, 3, 5, 7]),
          into: %{},
          do: {cell, ItemStack.new(name)}

    inputs = 0..8 |> Enum.map(&cells[&1]) |> List.to_tuple()
    Valimc.TestConn.replace(pid, &put_in(&1.inventory.table_inputs, inputs))

    client = client |> click(0, "quick_move") |> content(&(stack(&1, 45) != nil))
    pot = Enum.at(client.inventory.items, 45)
    assert pot.item_id == Data.item("decorated_pot")
    assert map_size(pot.components["minecraft:pot_decorations"]) == 4

    TestPlayer.tick(pid)
    state = TestPlayer.state(pid)
    assert Statistics.get(state, {:crafted, pot.item_id}) == 1
    pots = "minecraft:adventure/craft_decorated_pot_using_only_sherds"
    assert state.advancements |> Progress.criteria(pots) |> map_size() == 1
  end

  test "limited crafting gives nothing for an unknown recipe", ctx do
    before = GameRules.get(:limited_crafting)
    on_exit(fn -> GameRules.set(:limited_crafting, before) end)
    save(ctx, %{}, [])
    {client, pid} = TestPlayer.login(ctx)

    Valimc.TestConn.replace(pid, fn s ->
      put_in(s.inventory.slots[1], ItemStack.new("oak_log", 2))
    end)

    result = fn -> Inventory.crafting_result(TestPlayer.state(pid).inventory) end
    assert result.() != nil

    :ok = GameRules.set(:limited_crafting, true)
    {<<12, 1.0::float-32>>, client} = Client.await(client, :play, "game_event")
    TestWait.until(fn -> result.() == nil end)
    :ok = learn(pid, [@planks])
    {_, _client} = Client.await(client, :play, "recipe_book_add")
    assert result.() == ItemStack.new("oak_planks", 4)
  end

  defp command(ctx, input) do
    {x, y, z} = target(ctx)
    source = %{Source.rcon() | dimension: :overworld, position: {x + 0.5, y * 1.0, z + 0.5}}
    result = Valimc.Commands.run(source, input)
    {result, Source.collect(source)}
  end

  # What a client holds of the recipes, sent whole again; the book's part of it.
  defp resent(client) do
    {update, client} = Client.await(client, :play, "update_recipes")
    assert {_, ^update} = Recipes.packet()
    {_, client} = Client.await(client, :play, "recipe_book_settings")
    Client.await(client, :play, "recipe_book_add")
  end

  @tag :capture_log
  test "a pack's recipes come and go with /reload, and /recipe teaches them", ctx do
    pack = Path.join([ctx.base, "datapacks", "own"])

    shaped =
      ~s({"type":"crafting_shapeless","ingredients":["#t:own"],"result":{"id":"diamond","count":2}})

    on_exit(&Datapacks.reload/0)

    files = %{
      "pack.mcmeta" => ~s({"pack":{"description":"","min_format":121,"max_format":121}}),
      "data/t/tags/item/own.json" => ~s({"values":["stick"]}),
      "data/t/recipe/gems.json" => shaped,
      "data/t/recipe/bad.json" => ~s({"type":"crafting_shapeless"}),
      # The planks' own name, for something else.
      "data/minecraft/recipe/oak_planks.json" => String.replace(shaped, "#t:own", "oak_log")
    }

    for {name, text} <- files do
      File.mkdir_p!(Path.dirname(Path.join(pack, name)))
      File.write!(Path.join(pack, name), text)
    end

    save(ctx, %{36 => ItemStack.new("stick", 2)}, [@planks])
    {client, pid} = TestPlayer.login(ctx)
    client = Client.sync(client)
    start_supervised!({Datapacks, dir: ctx.base, name: :own_packs})
    {_, client} = resent(client)

    assert {:ok, "Unlocked 1 " <> _} = command(ctx, "recipe give #{ctx.name} t:gems")
    {_, client} = Client.await(client, :play, "recipe_book_add")
    client = client |> place(0, "t:gems") |> content()
    assert stack(client, 0) == item("diamond", 2) and stack(client, 1) == item("stick", 1)

    # A furnace that cooked by the pack's recipe, and the grid, once it is gone.
    {x, y, z} = target(ctx)
    furnace = ~s(furnace{Items:[{Slot:2b,id:"diamond",count:3}],RecipesUsed:{"t:gems":3}})
    command(ctx, "setblock #{x} #{y} #{z} #{furnace}")
    File.rm_rf!(pack)
    :ok = Datapacks.reload(:own_packs)
    {body, client} = resent(client)
    [{_, _, entry}] = Recipes.entries([@planks])
    assert body == IO.iodata_to_binary([1, entry, 0, 1])
    assert Inventory.crafting_result(TestPlayer.state(pid).inventory) == nil
    client = client |> open(ctx) |> click(2, "quick_move") |> content(&(stack(&1, 2) == nil))
    assert Enum.count(client.inventory.items, &(&1 == ItemStack.new("diamond", 3))) == 1
    Client.send_packet(client, :play, "container_close", Wire.varint(client.inventory.container))

    assert {:ok, "Can't find element 't:gems'" <> _} =
             command(ctx, "recipe give #{ctx.name} t:gems")

    command(ctx, "recipe take #{ctx.name} *")
    {body, client} = Client.await(client, :play, "recipe_book_remove")
    assert body == IO.iodata_to_binary([1, Wire.varint(number(@planks))])
    command(ctx, "recipe give #{ctx.name} *")
    {_, _client} = Client.await(client, :play, "recipe_book_add")
    assert MapSet.size(TestPlayer.state(pid).recipes) == length(Recipes.learnable()) + 1
  end
end
