defmodule Valimc.MobBrainRegionTest do
  @moduledoc """
  A brain mob in its owner (VMC-041a2): a summoned piglin sees a gold ingot
  lying near it, walks to it, takes it into its off hand and admires it;
  then it barters (VMC-043d): the ingot gone, the bartering table's items
  thrown near it. It takes one from a player's hand too, and drops what it
  keeps when it dies (VMC-043n).
  """
  use ExUnit.Case, async: true
  alias Valimc.Entity.{Body, Store}
  alias Valimc.Protocol.ItemStack
  alias Valimc.TestScope
  alias Valimc.World.Region

  setup do
    nonce = System.unique_integer([:positive])
    key = {67_000 + rem(nonce, 333) * 3, 2900}
    base = Path.join(System.tmp_dir!(), "valimc-mob-brain-#{nonce}")

    TestScope.isolate(TestScope.neighborhood(key),
      world_path: base,
      item_simulation: true,
      region_ticks: :manual
    )

    File.mkdir_p!(base)
    Valimc.TestDisk.write(base, key, :items, %{records: []})
    {:ok, owner} = Valimc.TestWorld.item_owner(key)
    {rx, rz} = key
    {x0, z0} = {rx * 128 + 8, rz * 128 + 8}
    stone = Valimc.Data.Blocks.default_state("stone")

    for x <- (x0 - 6)..(x0 + 6),
        z <- (z0 - 6)..(z0 + 6),
        do: Valimc.TestBlocks.set({x, 63, z}, stone)

    on_exit(fn ->
      for k <- TestScope.neighborhood(key), {pid, _} <- Valimc.TestWorld.registered(k) do
        try do
          :sys.resume(pid)
          TestScope.kill(pid)
        catch
          :exit, _ -> :ok
        end
      end

      File.rm_rf(base)
    end)

    %{key: key, owner: owner, at: {x0 + 0.5, z0 + 0.5}}
  end

  defp step(ctx, ticks) do
    {pid, _} = ctx.owner
    TestScope.simulate(pid, ctx.key)
    for _ <- 1..ticks, do: Region.step({pid, nil}, 1)
  end

  defp store(ctx), do: Valimc.TestRegion.section(ctx.owner).entities.store

  test "a piglin takes a gold ingot it sees into its off hand and admires it", ctx do
    {x, z} = ctx.at
    {:ok, piglin} = Body.new("minecraft:piglin")
    :ok = Region.drop_items(ctx.owner, [Store.body_record(piglin, <<21::128>>, {x, 64.0, z})])

    ingot = %{
      uuid: <<22::128>>,
      x: x + 3.0,
      y: 64.0,
      z: z + 2.0,
      stack: ItemStack.new("gold_ingot"),
      motion: %Valimc.Entity.ItemMotionState{on_ground: true}
    }

    :ok = Region.drop_items(ctx.owner, [ingot])

    Valimc.TestWait.until(fn ->
      step(ctx, 5)
      {:ok, {_, id, _}} = Store.find(store(ctx), <<21::128>>)
      offhand = Valimc.TestBodies.body(store(ctx).entries[id]).mob.equipment[:offhand]
      offhand != nil and offhand.item_id == Valimc.Protocol.ItemTypes.id("gold_ingot")
    end)

    {:ok, {_, id, _}} = Store.find(store(ctx), <<21::128>>)
    assert Valimc.TestBodies.activity(store(ctx).entries[id]) == :admire_item
    assert {:error, _} = Store.find(store(ctx), <<22::128>>)

    # Admired for 119 ticks, the ingot becomes its barter.
    gold = Valimc.Protocol.ItemTypes.id("gold_ingot")

    Valimc.TestWait.until(fn ->
      step(ctx, 10)

      Enum.any?(store(ctx).entries, fn {_, entry} ->
        entry.kind == :item and entry.stack.item_id != gold
      end)
    end)

    {:ok, {_, id, _}} = Store.find(store(ctx), <<21::128>>)
    assert Valimc.TestBodies.body(store(ctx).entries[id]).mob.equipment[:offhand] == nil
  end

  defp piglin(ctx, uuid, change) do
    {x, z} = ctx.at
    {:ok, piglin} = Body.new("minecraft:piglin")
    record = Store.body_record(change.(piglin), uuid, {x, 64.0, z})
    :ok = Region.drop_items(ctx.owner, [record])
    step(ctx, 1)
  end

  defp body(ctx, uuid) do
    {:ok, {_, id, _}} = Store.find(store(ctx), uuid)
    Valimc.TestBodies.body(store(ctx).entries[id])
  end

  test "a grown piglin takes one ingot from a player's hand, a baby or a busy one none", ctx do
    piglin(ctx, <<23::128>>, & &1)
    piglin(ctx, <<24::128>>, &%{&1 | data: %{&1.data | baby: true}})
    request = %{item: ItemStack.new("gold_ingot", 3), infinite: false, player: <<9::128>>}
    give = &Region.interact_entity(ctx.owner, &1, request)

    assert {:ok, %{hand: {:use, 1}}} = give.(<<23::128>>)
    assert %{count: 1, item_id: gold} = body(ctx, <<23::128>>).mob.equipment.offhand
    assert gold == request.item.item_id
    # It admires that one first.
    refute match?({:ok, %{hand: {:use, _}}}, give.(<<23::128>>))
    refute match?({:ok, %{hand: {:use, _}}}, give.(<<24::128>>))
    assert body(ctx, <<24::128>>).mob.equipment[:offhand] == nil
  end

  test "a piglin killed drops its inventory", ctx do
    kept = [ItemStack.new("gold_block", 2), ItemStack.new("gold_nugget", 9)]
    slots = kept ++ List.duplicate(nil, 6)
    piglin(ctx, <<25::128>>, &%{&1 | data: %{&1.data | inventory: slots}})
    assert body(ctx, <<25::128>>).data.inventory == slots

    {:ok, _} = Region.kill_entities(ctx.owner, [<<25::128>>])
    step(ctx, 1)
    dropped = for %{kind: :item, stack: s} <- Map.values(store(ctx).entries), do: s
    assert Enum.sort(dropped) == Enum.sort(kept)
  end
end
