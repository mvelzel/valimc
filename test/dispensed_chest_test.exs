defmodule Valimc.DispensedChestTest do
  @moduledoc """
  A dispenser puts a chest on a tame donkey in front of it that has none
  (VMC-046c3), and drops it before a wild one, a horse and one that has a chest.
  """
  use ExUnit.Case, async: true
  alias Valimc.Data.Blocks
  alias Valimc.Entity.{Body, Store}
  alias Valimc.Protocol.ItemStack
  alias Valimc.TestScope
  alias Valimc.World.{Containers, Region}

  setup do
    nonce = System.unique_integer([:positive])
    {rx, rz} = key = {121_000 + rem(nonce, 333) * 3, 3600}
    base = Path.join(System.tmp_dir!(), "valimc-bags-#{nonce}")
    TestScope.isolate(key, world_path: base, item_simulation: true, region_ticks: :manual)

    on_exit(fn ->
      for {pid, _} <- Valimc.TestWorld.registered(key), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    {:ok, owner} = Valimc.TestWorld.owner(key)
    :ok = TestScope.simulate(owner, key)
    {x, z} = {rx * 128 + 40, rz * 128 + 40}
    set(owner, for(dx <- 0..2, dz <- 0..2, do: {{x + dx, 69, z + dz}, "stone", %{}}))
    front = %{"facing" => "east", "triggered" => "false"}
    set(owner, [{{x, 70, z + 1}, "dispenser", front}])
    %{owner: owner, x: x, z: z, cell: {x, 70, z + 1}}
  end

  defp set(owner, edits) do
    edits =
      Map.new(edits, fn {cell, name, properties} ->
        state = Blocks.default_state(name)
        {cell, if(properties == %{}, do: state, else: Blocks.state(name, properties))}
      end)

    {:ok, observed} = Region.observe_blocks(owner, Map.keys(edits))
    {:ok, _} = Region.set_blocks(owner, observed.fence, edits)
  end

  # Whether the animal in front has a chest after the dispenser gave one, and
  # what fell out.
  defp fire(ctx, type, data) do
    {:ok, body} = Body.new(type)
    body = %{body | data: Map.merge(body.data, data)}
    uuid = <<System.unique_integer([:positive])::128>>
    place = {ctx.x + 1.5, 70.0, ctx.z + 1.5}
    :ok = Region.drop_items(ctx.owner, [Store.body_record(body, uuid, place)])

    Valimc.TestRegion.replace_section(ctx.owner, fn section ->
      {:ok, held} = Containers.observe(section.containers, ctx.cell)
      slots = put_elem(held.slots, 0, ItemStack.new("chest", 2))
      {:ok, next, _} = Containers.replace(section.containers, ctx.cell, held.revision, slots)
      %{section | containers: next}
    end)

    {x, y, z} = ctx.cell
    set(ctx.owner, [{{x, y + 1, z}, "redstone_block", %{}}])
    {:ok, _} = Region.step(ctx.owner, 6)
    set(ctx.owner, [{{x, y + 1, z}, "air", %{}}])
    {:ok, _} = Region.step(ctx.owner, 6)
    section = Valimc.TestRegion.section(ctx.owner)
    {:ok, held} = Containers.observe(section.containers, ctx.cell)
    {:ok, {_, id, _}} = Store.find(section.entities.store, uuid)
    chest = section.entities.store.entries[id].body.data[:chest]
    1 = elem(held.slots, 0).count
    {chest, for({_, %{kind: :item, stack: stack}} <- section.entities.store.entries, do: stack)}
  end

  for {name, type, data, chest, fallen} <- [
        {"a tame donkey takes it", "donkey", %{tame: true}, true, 0},
        {"a tame llama takes it", "llama", %{tame: true}, true, 0},
        {"a wild donkey does not", "donkey", %{tame: false}, false, 1},
        {"nor a mule that has one", "mule", %{tame: true, chest: true}, true, 1},
        {"nor a horse", "horse", %{tame: true}, false, 1}
      ] do
    @animal {"minecraft:" <> type, data}
    @expected {chest, fallen}
    test name, ctx do
      {type, data} = @animal
      {chest, fallen} = @expected
      {got, out} = fire(ctx, type, data)
      assert {got == true, out} == {chest, List.duplicate(ItemStack.new("chest"), fallen)}
    end
  end
end
