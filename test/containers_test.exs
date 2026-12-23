defmodule Valimc.ContainersTest do
  use ExUnit.Case, async: true
  alias Valimc.Protocol.ItemStack
  alias Valimc.World.Containers

  test "persisted sequence fences stale competing views and removed/recreated chests" do
    pos = {-1, 64, -1}
    key = {-1, -1}

    assert {:ok, first, %{revision: 1, slots: empty}} =
             Containers.create(%Containers{}, key, pos, 3)

    slots = put_elem(empty, 26, ItemStack.new("diamond", 3))
    assert {:ok, filled, %{revision: 2}} = Containers.replace(first, pos, 1, slots)
    assert {:error, :stale_container} = Containers.replace(filled, pos, 1, empty)
    assert {:error, :stale_container} = Containers.remove(filled, pos, 1)
    assert {:ok, removed, %{slots: ^slots}} = Containers.remove(filled, pos, 2)
    assert removed.entries == %{} and removed.sequence == 3

    assert {:ok, recreated, %{revision: 4, slots: ^empty}} =
             Containers.create(removed, key, pos, 3)

    assert {:error, :stale_container} = Containers.replace(recreated, pos, 2, slots)
    assert {:error, :container_exists} = Containers.create(recreated, key, pos, 3)
  end

  test "hoppers, droppers and dispensers keep their slots, cooldown and tick order (VMC-049a)" do
    key = {0, 0}
    {:ok, state, hopper} = Containers.create_machine(%Containers{}, key, {1, 64, 1}, :hopper)
    {:ok, state, chest} = Containers.create(state, key, {2, 64, 1}, 3)
    {:ok, state, dropper} = Containers.create_machine(state, key, {3, 64, 1}, :dropper)
    assert {tuple_size(hopper.slots), tuple_size(dropper.slots)} == {5, 9}
    assert hopper.cooldown == -1 and hopper.order == 1 and dropper.order == 3

    assert {:error, :invalid_container_kind} =
             Containers.create_machine(state, key, {4, 64, 1}, :chest)

    slots = put_elem(hopper.slots, 4, ItemStack.new("dirt", 7))
    {:ok, state, moved} = Containers.replace(state, {1, 64, 1}, hopper.revision, slots)
    # A cooldown alone keeps the revision; a stale one is refused.
    {:ok, state} = Containers.put_cooldown(state, {1, 64, 1}, moved.revision, 8)

    assert {:error, :stale_container} =
             Containers.put_cooldown(state, {1, 64, 1}, hopper.revision, 3)

    assert %{revision: revision, cooldown: 8, order: 1} = state.entries[{1, 64, 1}]
    assert revision == moved.revision

    assert {:error, :invalid_container_contents} =
             Containers.replace(state, {3, 64, 1}, dropper.revision, slots)

    assert state.entries[{2, 64, 1}] == chest
  end
end
