defmodule Valimc.LecternConnectionTest do
  @moduledoc """
  A player reads a lectern (VMC-032c6c): its screen with the book and the
  page in its data slot, a page button the view follows, and the take
  button, which closes the screen and puts the book in the inventory.
  """
  use ExUnit.Case, async: false
  @moduletag :tcp
  alias Valimc.Player.{GameMode, PlayerList}
  alias Valimc.Menus.Inventory
  alias Valimc.Player.State, as: PlayerState
  alias Valimc.Protocol.{ItemStack, Wire}
  alias Valimc.World.Containers
  alias Valimc.TestClient, as: Client

  setup do
    nonce = System.unique_integer([:positive])

    base =
      Path.join(System.tmp_dir!(), "valimc-lectern-view-#{System.os_time(:nanosecond)}-#{nonce}")

    previous = Valimc.config(:world_path)
    Application.put_env(:valimc, :world_path, base)
    key = {78_000 + rem(nonce, 3_333) * 3, 971}
    {rx, rz} = key
    span = Valimc.Data.Grid.region_size() * 16
    pose = %{x: rx * span + 40.5, y: 64.0, z: rz * span + 40.5, yaw: 0.0, pitch: 0.0}
    name = "Lect#{rem(nonce, 1_000_000_000)}"
    uuid = Valimc.Data.UUID.offline(name)

    on_exit(fn ->
      for player <- PlayerList.all(),
          player.name == name,
          do: DynamicSupervisor.terminate_child(Valimc.ConnectionSupervisor, player.pid)

      Application.put_env(:valimc, :world_path, previous)
      Valimc.TestScope.stop_neighbourhood(key, spawn: true)
      Valimc.TestScope.stop_players(base)
      Valimc.TestScope.await_checkpoints(base)
      File.rm_rf!(base)
    end)

    %{
      base: base,
      name: name,
      uuid: uuid,
      key: key,
      pose: pose,
      position: {floor(pose.x), 64, floor(pose.z) + 3}
    }
  end

  defp wait(fun, _budget \\ nil), do: Valimc.TestWait.until(fun)

  defp book(pages) do
    content = %{"pages" => for(n <- 1..pages, do: %{"raw" => "page #{n}", "filtered" => nil})}

    %{
      ItemStack.new("writable_book", 1)
      | components: %{"minecraft:writable_book_content" => content}
    }
  end

  defp seed(ctx) do
    seed_player(ctx, :survival, %Inventory{})

    {:ok, containers, entry} =
      Containers.create_owned(%Containers{}, ctx.key, ctx.position, :lectern)

    {:ok, containers, _} =
      Containers.put_holder(containers, ctx.position, entry.revision, %{slots: {book(3)}})

    {:ok, bytes} = Containers.encode(ctx.key, containers)
    Valimc.TestDisk.write(ctx.base, ctx.key, :containers, bytes)
    block = Valimc.Data.Blocks.state("lectern", %{"has_book" => "true"})
    Valimc.TestDisk.write(ctx.base, ctx.key, :blocks, %{ctx.position => block})
    :ok = Valimc.TestBlocks.set(ctx.position, block)
  end

  defp seed_player(ctx, mode, inventory) do
    player =
      Map.merge(ctx.pose, %{
        game_mode: GameMode.new(mode),
        abilities: Valimc.Player.Abilities.for_mode(mode)
      })

    {:ok, bytes} = PlayerState.encode(ctx.uuid, PlayerState.capture(player, inventory))
    path = Valimc.Player.Storage.path(ctx.base, ctx.uuid)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, bytes)
  end

  defp login(ctx) do
    {_, client} = Client.login(ctx.name)
    client = Client.load_world(client)
    pid = Enum.find(PlayerList.all(), &(&1.name == ctx.name)).pid
    Client.send_packet(client, :play, "player_loaded", <<>>)
    wait(fn -> Valimc.Player.Input.loaded?(Valimc.TestConn.state(pid).player.input) end)

    on_exit(fn ->
      Client.close(client)

      if Process.alive?(pid),
        do: DynamicSupervisor.terminate_child(Valimc.ConnectionSupervisor, pid)
    end)

    {client, pid}
  end

  defp use_menu(client, ctx, hand \\ 0) do
    Client.send_packet(client, :play, "use_item_on", [
      Wire.varint(hand),
      Wire.position(ctx.position),
      # Target the occupied underside so secondary-use negatives cannot place
      # the held item above the processor.
      <<0, 0.5::float-32, 0.5::float-32, 0.5::float-32, 0, 0, 1>>
    ])
  end

  defp content(client, predicate \\ fn _ -> true end) do
    {body, client} = Client.await(client, :play, "container_set_content")
    client = Client.auto_reply(client, :play, "container_set_content", body)
    {_, client} = Client.await(client, :play, "set_cursor_item")
    if predicate.(client.inventory), do: client, else: content(client, predicate)
  end

  # The containers as their owner's frames hold them, once it wrote them.
  defp stored(ctx) do
    with {:ok, {pid, _}} <- Valimc.TestWorld.existing_owner(ctx.key),
         do: Valimc.World.Region.flush(pid)

    {:ok, containers} =
      Containers.decode(Valimc.TestDisk.read(ctx.base, ctx.key, :containers), ctx.key)

    containers
  end

  # The page the view shows, once it shows `page` (a refresh repeats it).
  defp page(client, id, page) do
    {body, client} = Client.await(client, :play, "container_set_data")
    {^id, <<0::signed-16, shown::signed-16>>} = Wire.take_varint(body)
    if shown == page, do: client, else: page(client, id, page)
  end

  test "a lectern shows its book at its page, turns it and gives it up", ctx do
    seed(ctx)
    {client, pid} = login(ctx)
    use_menu(client, ctx)
    {_, client} = Client.await(client, :play, "block_changed_ack")
    {body, client} = Client.await(client, :play, "open_screen")
    {id, body} = Wire.take_varint(body)
    # `minecraft:lectern`, one slot and no inventory.
    assert {17, _} = Wire.take_varint(body)
    client = content(client)
    assert client.inventory.container == id and client.inventory.items == [book(3)]
    client = page(client, id, 0)

    # The next page: the owner moves it and the view follows.
    Client.send_packet(client, :play, "container_button_click", [Wire.varint(id), Wire.varint(2)])
    client = page(client, id, 1)

    wait(fn ->
      {:ok, entry} = Containers.observe(stored(ctx), ctx.position)
      entry.page == 1
    end)

    # Taking the book closes the screen and puts it in the inventory.
    Client.send_packet(client, :play, "container_button_click", [Wire.varint(id), Wire.varint(3)])
    {_, _client} = Client.await(client, :play, "container_close")

    wait(fn ->
      Valimc.Menus.Inventory.get(Valimc.TestConn.state(pid).inventory, 36) == book(3)
    end)

    wait(fn ->
      {:ok, entry} = Containers.observe(stored(ctx), ctx.position)
      entry.slots == {nil}
    end)
  end
end
