defmodule Valimc.CampfireRegionTest do
  @moduledoc """
  Campfires in their owner (VMC-032c6d): the owned entry a placed campfire
  gets, food put on by use, a douser putting it out, cooking with the
  furnaces' worker ticks (lit) and cooling (unlit), the cooked result dropped
  at the block, the items shown to clients, the spill on breaking and the
  slots and progress through a restart.
  """
  use ExUnit.Case, async: true
  alias Valimc.Blocks.Campfire
  alias Valimc.Data.Blocks, as: Registry
  alias Valimc.Protocol.{ItemStack, ItemTypes}
  alias Valimc.TestScope
  alias Valimc.World.{Containers, Region, RegionData}

  setup do
    nonce = System.unique_integer([:positive])
    key = {91_000 + rem(nonce, 3_333) * 3, 2611}
    {rx, rz} = key
    base = Path.join(System.tmp_dir!(), "valimc-campfire-#{nonce}")

    TestScope.isolate(key,
      world_path: base,
      region_ticks: :manual,
      regionizer: false,
      cooking_simulation: true
    )

    File.mkdir_p!(base)

    on_exit(fn ->
      for {pid, _} <- Valimc.TestWorld.registered(key), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    %{key: key, base: base, position: {rx * 128 + 40, 64, rz * 128 + 40}}
  end

  defp campfire(lit, name \\ "campfire"),
    do: Registry.state(name, %{"lit" => Atom.to_string(lit), "facing" => "east"})

  defp set(owner, edits) do
    {:ok, observed} = Region.observe_blocks(owner, Map.keys(edits))
    {:ok, _} = Region.set_blocks(owner, observed.fence, edits)
  end

  defp entry(owner, at), do: Valimc.TestRegion.section(owner).containers.entries[at]

  defp use(owner, {x, y, z} = at, held, mode \\ :survival) do
    Region.menu(owner, self(), at, %{
      kind: :open,
      mode: mode,
      eye: {x + 0.5, y + 1.6, z + 2.5},
      expires: Valimc.TestRegion.grant_expires(),
      hand: :main,
      secondary: false,
      main: held != nil,
      off: false,
      item: held && held.item_id,
      held: held
    })
  end

  defp count_of(stacks, name) do
    id = ItemTypes.id(name)
    for(%{item_id: ^id, count: n} <- stacks, do: n) |> Enum.sum()
  end

  defp seed(ctx, block, campfire) do
    {:ok, containers, entry} =
      Containers.create_owned(%Containers{}, ctx.key, ctx.position, :campfire)

    {:ok, containers, _} =
      Containers.replace_campfire(containers, ctx.position, entry.revision, campfire)

    Valimc.TestDisk.write(ctx.base, ctx.key, :containers, containers)
    Valimc.TestDisk.write(ctx.base, ctx.key, :blocks, %{ctx.position => block})
    state = RegionData.load(:overworld, ctx.key)
    chunk = Valimc.Data.Grid.chunk_key(elem(ctx.position, 0), elem(ctx.position, 2))
    {:noreply, state} = RegionData.handle_info({:ticket, self(), :forced, [chunk]}, state)
    state
  end

  defp tick(state) do
    state = RegionData.cooking_tick(state, System.monotonic_time(:millisecond))

    case Valimc.World.Jobs.get(state.jobs, :cooking) do
      %{token: token} ->
        epoch = state.epoch
        assert_receive {:resource, ^epoch, {:job, :cooking, ^token, _} = message}
        {:noreply, next} = RegionData.handle_info(message, state)
        next

      nil ->
        state
    end
  end

  defp items(state) do
    for {_, %{kind: :item, stack: stack}} <- state.entities.store.entries, do: stack
  end

  test "a lit campfire cooks each slot to its time, drops the result and keeps the progress",
       ctx do
    beef = ItemStack.new("beef")
    potato = ItemStack.new("potato")
    {:ok, c} = Campfire.place_food(%Campfire{}, beef)
    {:ok, c} = Campfire.place_food(c, potato)
    c = %{c | progress: {0, 590, 0, 0}}
    # What is done is heard (VMC-097a).
    alias Valimc.World.GameEvents
    GameEvents.listen(:ear, ctx.position, 8)

    state = Enum.reduce(1..10, seed(ctx, campfire(true), c), fn _, s -> tick(s) end)
    {:ok, %{campfire: after_ten}} = Containers.observe(state.containers, ctx.position)
    assert after_ten.slots == {beef, nil, nil, nil}
    assert after_ten.progress == {10, 600, 0, 0}
    assert count_of(items(state), "baked_potato") == 1
    assert [%{event: :block_change, source: nil}] = GameEvents.take()

    # The rest of the beef's time; nothing more after.
    state = Enum.reduce(1..592, state, fn _, s -> tick(s) end)
    {:ok, %{campfire: done}} = Containers.observe(state.containers, ctx.position)
    assert done.slots == {nil, nil, nil, nil} and done.progress == {600, 600, 0, 0}
    assert count_of(items(state), "cooked_beef") == 1

    # Dropped at the block's corner (`Containers.dropItemStack`).
    {x, y, z} = ctx.position

    for {_, %{kind: :item, entity: e}} <- state.entities.store.entries,
        do: assert(e.x >= x and e.x <= x + 1 and e.y >= y and e.z >= z and e.z <= z + 1)

    RegionData.terminate(:shutdown, state)
  end

  test "an unlit campfire cools by two a tick, and its slots and progress survive a restart",
       ctx do
    {:ok, c} = Campfire.place_food(%Campfire{}, ItemStack.new("cod"))
    c = %{c | progress: {100, 7, 0, 0}, totals: {600, 600, 0, 0}}

    state =
      Enum.reduce(1..10, seed(ctx, campfire(false, "soul_campfire"), c), fn _, s -> tick(s) end)

    {:ok, %{campfire: cooled}} = Containers.observe(state.containers, ctx.position)
    assert cooled.progress == {80, 0, 0, 0}
    assert cooled.slots == c.slots and items(state) == []

    RegionData.terminate(:shutdown, state)
    reloaded = RegionData.load(:overworld, ctx.key)
    assert {:ok, %{campfire: ^cooled}} = Containers.observe(reloaded.containers, ctx.position)
    RegionData.terminate(:shutdown, reloaded)
  end

  test "food goes on by use, a shovel puts it out, and breaking it spills the food", ctx do
    {:ok, owner} = Valimc.TestWorld.item_owner(ctx.key)
    at = ctx.position
    set(owner, %{at => campfire(true)})
    assert %{kind: :campfire, campfire: %Campfire{} = empty} = entry(owner, at)
    assert Campfire.empty?(empty)

    # Not a campfire input: the campfire passes the use on.
    assert :pass = use(owner, at, ItemStack.new("stone"))

    for {name, slot} <- Enum.with_index(~w(beef chicken kelp mutton)) do
      assert :food = use(owner, at, ItemStack.new(name, 5))
      assert elem(entry(owner, at).campfire.slots, slot) == ItemStack.new(name)
      assert elem(entry(owner, at).campfire.totals, slot) == 600
    end

    # A full campfire still takes the use (`CONSUME`), and changes nothing.
    full = entry(owner, at)
    assert :used = use(owner, at, ItemStack.new("rabbit"))
    assert entry(owner, at) == full

    # Clients see its items.
    assert {:ok, {_, [_, _, tag]}} = Region.block_entity_update(owner, at)
    assert tag == Campfire.update_tag(full.campfire)

    # A shovel douses it: unlit, the entry and its food stay.
    assert :sheared = use(owner, at, ItemStack.new("wooden_shovel"))
    assert Valimc.TestBlocks.get(at) == campfire(false)
    assert entry(owner, at).campfire.slots == full.campfire.slots
    assert :pass = use(owner, at, ItemStack.new("wooden_shovel"))

    block = Valimc.TestBlocks.get(at)

    assert :ok =
             Region.mine_block(
               owner,
               at,
               %{at => {block, Valimc.Blocks.after_removal(block)}},
               []
             )

    assert entry(owner, at) == nil
    spilled = items(Valimc.TestRegion.section(owner))

    assert Enum.map(~w(beef chicken kelp mutton), &count_of(spilled, &1)) == [1, 1, 1, 1]
  end
end
