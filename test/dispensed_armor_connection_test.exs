defmodule Valimc.DispensedArmorConnectionTest do
  @moduledoc """
  A dispenser puts armour on the player in front of it, whose place for it is
  free, and drops the second piece (VMC-097i, `EquipmentDispenseItemBehavior`).
  """
  use ExUnit.Case, async: false
  @moduletag :tcp

  alias Valimc.Data.Blocks
  alias Valimc.Menus.Inventory
  alias Valimc.Protocol.ItemStack
  alias Valimc.{TestPlayer, TestScope, TestWait, TestWorld}
  alias Valimc.TestClient, as: Client
  alias Valimc.World.{Containers, Region}

  setup do
    ctx = TestPlayer.scope("Dressed", {149_600, 991}, survival: {2, false})
    TestScope.isolate(TestScope.neighborhood(ctx.key), item_simulation: true)
    ctx
  end

  defp set(owner, edits) do
    {:ok, observed} = Region.observe_blocks(owner, Map.keys(edits))
    {:ok, _} = Region.set_blocks(owner, observed.fence, edits)
  end

  test "a dispenser dresses the player before it, once", ctx do
    TestPlayer.save(ctx, ctx.pose, %Inventory{})
    {client, pid} = TestPlayer.login(ctx)
    {:ok, owner} = TestWorld.owner(ctx.key)
    {x, z} = {floor(ctx.pose.x), floor(ctx.pose.z)}
    cell = {x - 1, 64, z}
    facing = %{"facing" => "east", "triggered" => "false"}
    set(owner, %{cell => Blocks.state("dispenser", facing)})
    helmet = ItemStack.new("iron_helmet")

    Valimc.TestRegion.replace_section(owner, fn section ->
      {:ok, held} = Containers.observe(section.containers, cell)
      slots = held.slots |> put_elem(0, helmet) |> put_elem(1, helmet)
      {:ok, next, _} = Containers.replace(section.containers, cell, held.revision, slots)
      %{section | containers: next}
    end)

    lever = {x - 1, 65, z}

    left = fn ->
      {:ok, held} = Containers.observe(Valimc.TestRegion.section(owner).containers, cell)
      Enum.count(Tuple.to_list(held.slots), &(&1 != nil))
    end

    set(owner, %{lever => Blocks.default_state("redstone_block")})
    TestWait.until(fn -> left.() == 1 end)
    TestWait.until(fn -> TestPlayer.state(pid).inventory.slots[5] == helmet end)

    set(owner, %{lever => Blocks.default_state("air")})
    Process.sleep(200)
    set(owner, %{lever => Blocks.default_state("redstone_block")})
    TestWait.until(fn -> left.() == 0 end)

    TestWait.until(fn ->
      # It fell before the player, who may have picked it up by now.
      entries = Valimc.TestRegion.section(owner).entities.store.entries
      held = Map.delete(TestPlayer.state(pid).inventory.slots, 5)
      helmet in for({_, %{kind: :item, stack: s}} <- entries, do: s) or helmet in Map.values(held)
    end)

    assert TestPlayer.state(pid).inventory.slots[5] == helmet
    Client.close(client)
  end
end
