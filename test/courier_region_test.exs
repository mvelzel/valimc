defmodule Valimc.CourierRegionTest do
  @moduledoc """
  Copper golems carrying items in region owners (VMC-043m3): from a copper
  chest to a trapped or plain one across a section line, both lids and the
  trapped chest's signal, no item gained or lost through ticks, a player at the
  chest and a crash. What a golem does when is `check_mob_ai.exs`'s.
  """
  use ExUnit.Case, async: true
  alias Valimc.Data.Blocks
  alias Valimc.Entity.{Body, NativeBody, Store}
  alias Valimc.Protocol.ItemStack
  alias Valimc.TestScope
  alias Valimc.World.{Containers, ContainerViewers, Region}

  setup do
    nonce = System.unique_integer([:positive])
    a = {121_000 + rem(nonce, 3_333) * 3, 3650}
    b = {elem(a, 0) + 1, 3650}
    base = Path.join(System.tmp_dir!(), "valimc-couriers-#{nonce}")

    TestScope.isolate([a, b],
      world_path: base,
      item_simulation: true,
      region_ticks: :manual,
      regionizer: false
    )

    on_exit(fn ->
      for key <- [a, b],
          {pid, _} <- Valimc.TestWorld.registered(key),
          do: TestScope.kill(pid)

      File.rm_rf(base)
    end)

    {:ok, {pa, _} = owner} = Valimc.TestWorld.owner(a)
    {:ok, {pb, _} = other} = Valimc.TestWorld.owner(b)
    TestScope.simulate(owner, a)
    TestScope.simulate(other, b)
    {ax, az} = a
    edge = {ax * 128 + 128, az * 128 + 40}
    ctx = %{a: a, b: b, owner: owner, other: other, pa: pa, pb: pb, edge: edge}

    for dx <- -6..5 do
      side = if dx < 0, do: owner, else: other
      set(side, for(dz <- -3..3, do: {at(ctx, dx, dz, 69), Blocks.default_state("stone")}))
    end

    ctx
  end

  defp at(%{edge: {x, z}}, dx, dz, y \\ 70), do: {x + dx, y, z + dz}

  defp set(owner, edits) do
    edits = Map.new(edits)
    {:ok, observed} = Region.observe_blocks(owner, Map.keys(edits))
    {:ok, _} = Region.set_blocks(owner, observed.fence, edits)
  end

  defp fill(owner, position, stacks) do
    Valimc.TestRegion.replace_section(owner, fn section ->
      {:ok, held} = Containers.observe(section.containers, position)
      slots = List.to_tuple(stacks ++ List.duplicate(nil, 27 - length(stacks)))
      {:ok, next, _} = Containers.replace(section.containers, position, held.revision, slots)
      %{section | containers: next}
    end)
  end

  defp summon(owner, {x, y, z}) do
    {:ok, body} = Body.new("minecraft:copper_golem")
    place = {x + 0.5, y * 1.0, z + 0.5}
    :ok = Region.drop_items(owner, [Store.body_record(body, "courier-golem-00", place)])
  end

  defp group(ctx) do
    {:ok, [_]} = Region.hand_over(ctx.pb, ctx.pa)

    Valimc.TestWait.until(fn ->
      match?({pid, _, _} when pid == ctx.pa, Valimc.TestWorld.lookup(ctx.b))
    end)
  end

  defp held(entry), do: entry.body |> NativeBody.equipment() |> Map.get(:mainhand)

  # Every item in the chests, on the ground and in golems' hands, by id.
  defp census(owner, key) do
    section = Valimc.TestRegion.section(owner, key)
    stored = for {_, e} <- section.containers.entries, s <- Tuple.to_list(e.slots), s, do: s

    loose =
      for {_, entry} <- section.entities.store.entries,
          stack <- [if(entry.kind == :item, do: entry.stack, else: held(entry))],
          stack != nil,
          do: stack

    Enum.reduce(stored ++ loose, %{}, fn s, acc ->
      Map.update(acc, s.item_id, s.count, &(&1 + s.count))
    end)
  end

  defp census(ctx),
    do: Map.merge(census(ctx.pa, ctx.a), census(ctx.pa, ctx.b), fn _, a, b -> a + b end)

  defp count(owner, key, position) do
    entry = Valimc.TestRegion.section(owner, key).containers.entries[position]
    Enum.sum(for s <- Tuple.to_list(entry.slots), s, do: s.count)
  end

  defp open(owner, key, position),
    do:
      ContainerViewers.open_count(
        Valimc.TestRegion.section(owner, key).container_viewers,
        position
      )

  test "a golem empties a copper chest into a trapped one across a section line", ctx do
    {from, to} = {at(ctx, -4, 0), at(ctx, 3, 0)}
    dust = at(ctx, 3, 1)
    set(ctx.owner, [{from, Blocks.default_state("copper_chest")}])

    set(ctx.other, [
      {to, Blocks.default_state("trapped_chest")},
      {dust, Blocks.default_state("redstone_wire")}
    ])

    fill(ctx.owner, from, [ItemStack.new("diamond", 40)])
    group(ctx)
    summon(ctx.owner, at(ctx, -2, 1))
    before = census(ctx)
    diamond = ItemStack.new("diamond").item_id
    assert before == %{diamond => 40}

    seen =
      Enum.reduce_while(1..4000, MapSet.new(), fn _, seen ->
        {:ok, _} = Region.step(ctx.owner, 1)
        assert census(ctx) == before
        lids = {open(ctx.pa, ctx.a, from), open(ctx.pa, ctx.b, to)}
        wire = Valimc.TestBlocks.get(dust)
        power = Map.new(Blocks.properties(wire))["power"]
        # The signal is the golem's hold on the lid.
        assert power == to_string(elem(lids, 1))
        seen = MapSet.put(seen, lids)
        done = count(ctx.pa, ctx.b, to) == 40 and lids == {0, 0}
        if done, do: {:halt, seen}, else: {:cont, seen}
      end)

    assert seen == MapSet.new([{0, 0}, {1, 0}, {0, 1}])
    assert count(ctx.pa, ctx.b, to) == 40
  end

  test "a crash on its way neither loses nor doubles what it carries", ctx do
    {from, to} = {at(ctx, -4, 0), at(ctx, 3, 0)}
    set(ctx.owner, [{from, Blocks.default_state("copper_chest")}])
    set(ctx.other, [{to, Blocks.default_state("chest")}])
    fill(ctx.owner, from, [ItemStack.new("diamond", 40)])
    group(ctx)
    summon(ctx.owner, at(ctx, -2, 1))
    before = census(ctx)

    Enum.find(1..2000, fn _ ->
      {:ok, _} = Region.step(ctx.owner, 1)
      count(ctx.pa, ctx.a, from) < 40
    end) || flunk("nothing taken")

    :ok = Region.flush(ctx.pa)
    {:ok, _} = Region.step(ctx.owner, 70)
    TestScope.kill(ctx.pa)
    {:ok, {pa, _}} = Valimc.TestWorld.owner(ctx.a)
    {:ok, {pb, _}} = Valimc.TestWorld.owner(ctx.b)

    assert Map.merge(census(pa, ctx.a), census(pb, ctx.b), fn _, a, b -> a + b end) == before
  end

  test "a golem passes a locked chest by, and one a cat sits on", ctx do
    {locked, free, sat} = {at(ctx, -4, 0), at(ctx, -5, -2), at(ctx, -2, 2)}
    copper = Blocks.default_state("copper_chest")
    set(ctx.owner, [{locked, copper}, {free, copper}, {sat, copper}])
    {:ok, cat} = Body.new("minecraft:cat")

    cat = %{
      cat
      | data: %{cat.data | tame: true, ordered: true, sitting: true},
        mob: %{cat.mob | no_ai: true}
    }

    {x, y, z} = sat
    cat = Store.body_record(cat, "courier-cat-0000", {x + 0.5, y + 0.875, z + 0.5})
    :ok = Region.drop_items(ctx.owner, [cat])
    for chest <- [locked, free, sat], do: fill(ctx.owner, chest, [ItemStack.new("diamond", 40)])

    Valimc.TestRegion.replace_section(ctx.owner, fn section ->
      lock = Valimc.Blocks.Lock.read({:compound, %{"items" => {:string, "minecraft:stick"}}})
      put_in(section.containers.entries[locked][:lock], lock)
    end)

    group(ctx)
    summon(ctx.owner, at(ctx, -3, 1))

    Enum.find(1..2000, fn _ ->
      {:ok, _} = Region.step(ctx.owner, 1)
      assert open(ctx.pa, ctx.a, locked) == 0
      count(ctx.pa, ctx.a, free) == 24
    end) || flunk("nothing taken")

    assert count(ctx.pa, ctx.a, locked) == 40
    assert count(ctx.pa, ctx.a, sat) == 40
  end

  test "a golem waits for a chest a player has open", ctx do
    from = at(ctx, -4, 0)
    set(ctx.owner, [{from, Blocks.default_state("copper_chest")}])
    fill(ctx.owner, from, [ItemStack.new("diamond", 40)])
    group(ctx)
    ref = make_ref()
    {x, y, z} = from

    {:chest, _, _} =
      Region.menu(ctx.owner, self(), from, %{
        kind: :subscribe,
        menu: :chest,
        view_ref: ref,
        mode: :survival,
        eye: {x + 0.5, y + 1.6, z + 2.5},
        expires: Valimc.TestRegion.grant_expires(),
        hand: :main,
        secondary: false,
        main: false,
        off: false
      })

    summon(ctx.owner, at(ctx, -2, 1))
    {:ok, _} = Region.step(ctx.owner, 400)
    assert count(ctx.pa, ctx.a, from) == 40
    assert open(ctx.pa, ctx.a, from) == 1
    Region.unsubscribe_container(ctx.owner, self(), ref)

    Enum.find(1..600, fn _ ->
      {:ok, _} = Region.step(ctx.owner, 1)
      count(ctx.pa, ctx.a, from) == 24
    end) || flunk("nothing taken")

    assert open(ctx.pa, ctx.a, from) == 0
  end
end
