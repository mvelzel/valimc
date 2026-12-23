defmodule Valimc.MountMenuConnectionTest do
  @moduledoc """
  What a donkey wears and carries over the wire (VMC-046c3): a chest and a
  saddle by hand, its menu opened sneaking and by its rider's inventory key,
  two players at the same stacks, a crash, and its end, which closes both
  menus and leaves everything on the ground once.
  """
  use ExUnit.Case, async: false
  @moduletag :tcp
  @moduletag timeout: 180_000
  alias Valimc.Entity.{Body, EntityTag, Store}
  alias Valimc.Menus.Inventory
  alias Valimc.Protocol.{ItemStack, Wire}
  alias Valimc.TestClient, as: Client
  alias Valimc.{TestConn, TestPlayer, TestScope, TestWait, TestWorld}
  alias Valimc.World.Region

  @donkey <<46::128>>
  # `ServerboundPlayerCommandPacket.Action.OPEN_INVENTORY`
  @open_inventory 5

  setup do
    ctx =
      TestPlayer.scope("Bags", {52_000, 1_020}, cleanup_radius: 1, survival: {2, false})

    TestScope.isolate(TestScope.neighborhood(ctx.key, 1), item_simulation: true)

    pose =
      Map.merge(ctx.pose, %{
        game_mode: Valimc.Player.GameMode.new(:survival),
        abilities: Valimc.Player.Abilities.for_mode(:survival)
      })

    %{ctx | pose: pose}
  end

  defp save(ctx, items) do
    slots = for {slot, name, count} <- items, into: %{}, do: {slot, ItemStack.new(name, count)}
    TestPlayer.save(ctx, ctx.pose, %Inventory{slots: slots})
  end

  # Another player at the same place.
  defp second(ctx) do
    other = TestPlayer.scope("Rider", {52_000, 1_020})
    Application.put_env(:valimc, :world_path, ctx.base)
    other = %{other | base: ctx.base, path: Valimc.Player.Storage.path(ctx.base, other.uuid)}
    TestPlayer.save(other, ctx.pose, Inventory.new())
    other
  end

  defp donkey(ctx, data) do
    data = Map.merge(%{"Tame" => {:byte, 1}, "NoAI" => {:byte, 1}}, data)
    {:ok, body} = Body.new("minecraft:donkey")
    {patch, left} = EntityTag.read("minecraft:donkey", data)
    true = left == %{}
    {:ok, owner} = TestWorld.owner(ctx.key)
    at = {ctx.pose.x + 1.5, 64.0, ctx.pose.z}
    record = Store.body_record(EntityTag.apply(body, patch), @donkey, at)
    :ok = Region.drop_items(owner, [record])
    TestWait.until(fn -> record(ctx) && entry(ctx).entity.entity_id end)
  end

  defp store(ctx) do
    {:ok, {pid, _}} = TestWorld.existing_owner(ctx.key)
    :sys.get_state(pid).sections[ctx.key].resource.entities.store
  end

  defp entry(ctx) do
    store = store(ctx)

    case Store.find(store, @donkey) do
      {:ok, {_, id, _}} -> store.entries[id]
      _ -> nil
    end
  catch
    _, _ -> nil
  end

  defp record(ctx) do
    with %{native: ref, entity: %{entity_id: id}} <- entry(ctx),
         [record] <- Valimc.Native.mob_section_records(ref, [id]) do
      record
    else
      _ -> nil
    end
  end

  # What it wears and carries, `{name, count}` by slot.
  defp load(ctx) do
    %{data: %{items: items}, mob: %{equipment: equipment}} = record(ctx)
    for {slot, stack} <- Map.merge(items, equipment), stack, into: %{}, do: {slot, short(stack)}
  end

  defp short(stack), do: {name(stack), stack.count}
  defp name(stack), do: Valimc.Protocol.ItemTypes.item(stack.item_id)["name"]

  defp fallen(ctx) do
    Enum.sort(
      for {_, %{kind: :item} = entry} <- store(ctx).entries,
          do: short(entry.stack)
    )
  end

  defp player(pid), do: TestConn.state(pid).player

  defp held(pid, item) do
    inventory = TestConn.state(pid).inventory
    stacks = Enum.reject([inventory.carried | Map.values(inventory.slots)], &is_nil/1)
    Enum.sum(for stack <- stacks, name(stack) == item, do: stack.count)
  end

  defp hold(client, pid, slot) do
    Client.send_packet(client, :play, "set_carried_item", <<slot::16>>)
    TestWait.until(fn -> TestConn.state(pid).inventory.selected == slot end)
    client
  end

  defp interact(client, id, sneaking \\ 0) do
    use = [Wire.varint(id), Wire.varint(0), <<0, sneaking>>]
    Client.send_packet(client, :play, "interact", use)
  end

  defp click(client, menu, slot, action, button \\ 0) do
    Client.send_packet(client, :play, "container_click", [
      Wire.varint(menu),
      <<0, slot::signed-16, button::signed-8>>,
      Wire.varint(Valimc.Protocol.ItemTypes.input_id(action)),
      <<0, 0>>
    ])
  end

  defp opened(client, pid, id, columns) do
    {screen, client} = Client.await(client, :play, "mount_screen_open")
    {menu, screen} = Wire.take_varint(screen)
    assert {^columns, <<^id::signed-32>>} = Wire.take_varint(screen)
    assert %{kind: :vehicle, id: ^menu} = TestConn.state(pid).table_menu
    {client, menu}
  end

  test "two players share a donkey's saddle and chest until it dies", ctx do
    save(ctx, [{36, "chest", 1}, {37, "saddle", 1}, {38, "diamond", 5}])
    {client, pid} = TestPlayer.login(ctx)
    {client2, pid2} = TestPlayer.login(second(ctx))
    id = donkey(ctx, %{})

    # Sneaking opens its menu, which closes when a chest widens it.
    {client2, _} = client2 |> interact(id, 1) |> opened(pid2, id, 0)
    client |> hold(pid, 0) |> interact(id)
    TestWait.until(fn -> record(ctx).data.chest end)
    assert held(pid, "minecraft:chest") == 0
    TestPlayer.tick(pid2)
    {_, client2} = Client.await(client2, :play, "container_close")

    # From the hotbar, after 2 slots, 15 of the chest and 27: the saddle goes
    # on it, the diamonds in its chest.
    {client, menu} = client |> interact(id, 1) |> opened(pid, id, 5)
    click(client, menu, 45, "quick_move")
    TestWait.until(fn -> load(ctx) == %{saddle: {"minecraft:saddle", 1}} end)
    click(client, menu, 46, "quick_move")
    TestWait.until(fn -> load(ctx)[0] == {"minecraft:diamond", 5} end)

    # Its rider opens it with the inventory key, and both take the same stack.
    interact(client2, id)
    TestWait.until(fn -> player(pid2)[:vehicle] end)
    key = [Wire.varint(player(pid2).entity_id), Wire.varint(@open_inventory), Wire.varint(0)]
    Client.send_packet(client2, :play, "player_command", key)
    {client2, menu2} = opened(client2, pid2, id, 5)
    click(client, menu, 2, "pickup", 1)
    TestWait.until(fn -> held(pid, "minecraft:diamond") == 3 end)
    click(client2, menu2, 2, "quick_move")
    TestWait.until(fn -> held(pid2, "minecraft:diamond") == 2 end)
    click(client, menu, 3, "pickup", 1)
    TestWait.until(fn -> load(ctx)[1] == {"minecraft:diamond", 1} end)
    # Neither goes where it is not made for.
    click(client, menu, 1, "pickup", 0)
    click(client, menu, 0, "pickup", 0)
    Client.barrier(client)
    assert load(ctx) == %{:saddle => {"minecraft:saddle", 1}, 1 => {"minecraft:diamond", 1}}

    # Its end: all it had falls once, and both menus close.
    {:ok, owner} = TestWorld.existing_owner(ctx.key)
    source = Valimc.Living.DamageSource.new(:generic_kill)
    {:ok, _} = Region.hurt_entity(owner, @donkey, %{source: source, amount: 500.0, attacker: nil})
    for p <- [pid, pid2], do: TestPlayer.tick(p)
    for c <- [client, client2], do: {_, _} = Client.await(c, :play, "container_close")
    assert TestConn.state(pid).table_menu == nil

    # The diamonds on the cursor went back to their player, the rest lies
    # there or is picked up.
    all = [{"minecraft:chest", 1}, {"minecraft:diamond", 5}, {"minecraft:saddle", 1}]

    TestWait.until(fn ->
      lying = fallen(ctx)

      Enum.all?(all, fn {name, count} ->
        ground = Enum.sum(for {^name, n} <- lying, do: n)
        ground + held(pid, name) + held(pid2, name) == count
      end)
    end)
  end

  test "its chest outlives a crash, and shears take off what it wears", ctx do
    save(ctx, [{36, "shears", 1}, {37, "emerald", 3}])
    {client, pid} = TestPlayer.login(ctx)

    stack = fn name, count, more ->
      {:compound,
       Map.merge(more, %{"id" => {:string, "minecraft:" <> name}, "count" => {:int, count}})}
    end

    id =
      donkey(ctx, %{
        "ChestedHorse" => {:byte, 1},
        "Items" => Valimc.Data.NBT.list([stack.("apple", 4, %{"Slot" => {:byte, 14}})]),
        "equipment" => {:compound, %{"saddle" => stack.("saddle", 1, %{})}}
      })

    {client, menu} = client |> interact(id, 1) |> opened(pid, id, 5)
    click(client, menu, 45, "quick_move")

    all = %{
      :saddle => {"minecraft:saddle", 1},
      0 => {"minecraft:emerald", 3},
      14 => {"minecraft:apple", 4}
    }

    TestWait.until(fn -> load(ctx) == all end)
    assert held(pid, "minecraft:emerald") == 0

    Client.send_packet(client, :play, "container_close", Wire.varint(menu))
    TestWait.until(fn -> TestConn.state(pid).table_menu == nil end)
    client |> hold(pid, 0) |> interact(id)
    TestWait.until(fn -> load(ctx) == Map.delete(all, :saddle) end)
    assert held(pid, "minecraft:shears") == 1

    TestWait.until(fn ->
      TestConn.state(pid).inventory.slots[36].components["minecraft:damage"] == 1
    end)

    Client.close(client)
    TestWait.until(fn -> Registry.lookup(Valimc.PlayerRegistry, ctx.uuid) == [] end)
    {:ok, {group, _}} = TestWorld.existing_owner(ctx.key)
    TestScope.kill(group)
    {:ok, _} = TestWorld.owner(ctx.key)
    TestWait.until(fn -> record(ctx) && load(ctx) == Map.delete(all, :saddle) end)
    {:ok, _, state} = Valimc.Player.Storage.read(ctx.base, ctx.uuid)
    refute Enum.any?(Map.values(state.inventory.slots), &(&1 && name(&1) == "minecraft:emerald"))
  end
end
