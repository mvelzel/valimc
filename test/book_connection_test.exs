defmodule Valimc.BookConnectionTest do
  @moduledoc """
  A player's books over the wire (VMC-051b): written in, signed and opened;
  a book with a selector resolved when it is first opened or put on a lectern;
  all of it there after logging in again.
  """
  use ExUnit.Case, async: false
  @moduletag :tcp
  alias Valimc.Data.Blocks
  alias Valimc.Menus.Inventory
  alias Valimc.Player.{GameMode, Statistics}
  alias Valimc.Protocol.{Books, ItemStack, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.{TestBlocks, TestConn, TestPlayer, TestWait}

  defp unresolved(title) do
    click =
      {:compound, %{"action" => {:string, "change_page"}, "page" => {:int, 1}}}

    page =
      {:compound,
       %{
         "text" => {:string, "For "},
         "click_event" => click,
         "extra" => {:list, {:compound, [%{"selector" => {:string, "@s"}}]}}
       }}

    content = %{
      "title" => %{"raw" => title, "filtered" => nil},
      "author" => "Somebody",
      "generation" => 1,
      "pages" => [%{"raw" => page, "filtered" => nil}],
      "resolved" => false
    }

    %{ItemStack.new("written_book") | components: %{"minecraft:written_book_content" => content}}
  end

  setup do
    ctx = TestPlayer.scope("Book", {72_000, 1410})

    inventory =
      for {slot, stack} <- %{
            36 => ItemStack.new("writable_book"),
            37 => unresolved("Lectern"),
            45 => unresolved("Hand")
          },
          reduce: Inventory.new() do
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
    Map.put(ctx, :lectern, {floor(ctx.pose.x), 64, floor(ctx.pose.z) + 2})
  end

  defp edit(client, slot, pages, title) do
    Client.send_packet(client, :play, "edit_book", [
      Wire.varint(slot),
      Wire.varint(length(pages)),
      Enum.map(pages, &Wire.string/1),
      if(title, do: [<<1>>, Wire.string(title)], else: <<0>>)
    ])
  end

  defp use_item(client, hand, sequence),
    do:
      Client.send_packet(
        client,
        :play,
        "use_item",
        [<<hand>>, Wire.varint(sequence), <<0.0::float-32, 0.0::float-32>>]
      )

  defp held(pid, slot), do: Inventory.get(TestConn.state(pid).inventory, slot)

  # The resolved page: the player's name, which keeps its click and hover.
  defp named?(stack, name) do
    %{"resolved" => true, "pages" => [%{"raw" => {:compound, page}}]} = Books.content(stack)
    {:list, {:compound, [part]}} = page["extra"]

    page["click_event"] != nil and part["text"] == {:string, name} and
      match?({:compound, %{"action" => {:string, "show_entity"}}}, part["hover_event"])
  end

  test "books are written, signed, opened and resolved, and stay so", ctx do
    {client, pid} = TestPlayer.login(ctx)

    edit(client, 0, ["One", "Two\nlines"], nil)
    TestWait.until(fn -> held(pid, 36) != ItemStack.new("writable_book") end)

    assert %{"pages" => [%{"raw" => "One"}, %{"raw" => "Two\nlines"}]} =
             held(pid, 36).components["minecraft:writable_book_content"]

    # A slot that is no hotbar slot, and one without a book and quill.
    edit(client, 9, ["No"], "No")
    edit(client, 1, ["No"], "No")
    edit(client, 0, ["One", "Two"], "Title")
    TestWait.until(fn -> Books.written?(held(pid, 36)) end)

    assert %{
             "author" => author,
             "generation" => 0,
             "resolved" => true,
             "title" => %{"raw" => "Title"},
             "pages" => [%{"raw" => {:string, "One"}}, %{"raw" => {:string, "Two"}}]
           } = Books.content(held(pid, 36))

    assert author == ctx.name
    assert held(pid, 37) == unresolved("Lectern")

    # The signed book opens as it is; the other one is resolved first.
    use_item(client, 0, 1)
    {<<0>>, client} = Client.await(client, :play, "open_book")
    use_item(client, 1, 2)
    {<<1>>, client} = Client.await(client, :play, "open_book")
    assert named?(held(pid, 45), ctx.name)
    used = {:used, held(pid, 45).item_id}
    # The statistics screen, which takes what this untimed group has not yet.
    Client.send_packet(client, :play, "client_command", Wire.varint(1))
    {_, client} = Client.await(client, :play, "award_stats")
    assert Statistics.get(TestConn.state(pid), used) == 2

    # On a lectern the text is resolved too, while the book goes on it.
    :ok = TestBlocks.set(ctx.lectern, Blocks.default_state("lectern"))
    Client.send_packet(client, :play, "set_carried_item", <<1::signed-16>>)

    Client.send_packet(client, :play, "use_item_on", [
      Wire.varint(0),
      Wire.position(ctx.lectern),
      <<2, 0.5::float-32, 0.5::float-32, 0.0::float-32, 0, 0, 3>>
    ])

    lectern = fn ->
      {:ok, owner} = Valimc.TestWorld.existing_owner(ctx.key)
      Valimc.TestRegion.section(owner).containers.entries[ctx.lectern]
    end

    TestWait.until(fn ->
      entry = lectern.()

      entry != nil and match?({%ItemStack{}}, entry.slots) and
        not Books.unresolved?(elem(entry.slots, 0))
    end)

    assert named?(elem(lectern.().slots, 0), ctx.name)
    assert held(pid, 37) == nil

    TestPlayer.checkpointed(pid)
    Client.close(client)
    TestWait.until(fn -> not Process.alive?(pid) end)
    {client, pid} = TestPlayer.login(ctx)
    assert %{"title" => %{"raw" => "Title"}} = Books.content(held(pid, 36))
    assert named?(held(pid, 45), ctx.name)

    # A page past its limit ends the connection.
    edit(client, 0, [String.duplicate("x", 1025)], nil)
    TestWait.until(fn -> not Process.alive?(pid) end)
  end
end
