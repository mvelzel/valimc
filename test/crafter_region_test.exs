defmodule Valimc.CrafterTest do
  @moduledoc """
  A crafter's grid rules (VMC-032c6e): slot toggles on empty slots, the
  hoppers' smart distribution, the comparator signal, the craft's result,
  remainders and shrunk grid, and the snapshot round trip.
  """
  use ExUnit.Case, async: true
  alias Valimc.Blocks.{Crafter, ItemTransfer}
  alias Valimc.Protocol.ItemStack
  alias Valimc.World.Containers

  defp grid(stacks), do: %{Crafter.new() | slots: List.to_tuple(stacks)}

  test "only empty slots toggle, and the signal counts filled and disabled slots" do
    crafter = grid([ItemStack.new("dirt") | List.duplicate(nil, 8)])
    assert Crafter.set_slot_state(crafter, 0, false) == crafter
    off = Crafter.set_slot_state(crafter, 4, false)
    assert Crafter.disabled?(off.disabled, 4)
    assert Crafter.signal(off) == 2

    assert Crafter.data(off, Valimc.Data.Blocks.default_state("crafter")) == [
             0,
             0,
             0,
             0,
             1,
             0,
             0,
             0,
             0,
             0
           ]

    assert Crafter.set_slot_state(off, 4, true) == crafter
  end

  test "hoppers fill the least filled enabled slot (`canPlaceItem`)" do
    crafter = Crafter.set_slot_state(Crafter.new(), 1, false)

    filled =
      Enum.reduce(1..10, crafter, fn _, acc ->
        {next, nil, _} = ItemTransfer.add(acc, ItemStack.new("oak_planks"), :up)
        next
      end)

    counts = for slot <- 0..8, do: (elem(filled.slots, slot) || %{count: 0}).count
    # Each slot gets one, then slot 0, then slot 2: a later slot holding
    # fewer keeps the earlier one from filling.
    assert counts == [2, 0, 2, 1, 1, 1, 1, 1, 1]
  end

  test "a craft takes one of each filled slot and gives the result and remainders" do
    planks = ItemStack.new("oak_planks", 3)
    crafter = grid([planks, planks, nil, planks, planks, nil, nil, nil, nil])
    assert {:ok, result, [], next} = Crafter.craft(crafter)
    assert result == ItemStack.new("crafting_table")
    assert next.ticks == 6
    assert elem(next.slots, 0) == ItemStack.new("oak_planks", 2)

    honey = grid([ItemStack.new("honey_bottle") | List.duplicate(nil, 8)])
    assert {:ok, sugar, [bottle], emptied} = Crafter.craft(honey)
    assert sugar == ItemStack.new("sugar", 3)
    assert bottle == ItemStack.new("glass_bottle")
    assert emptied.slots == Tuple.duplicate(nil, 9)

    assert Crafter.craft(grid([ItemStack.new("dirt") | List.duplicate(nil, 8)])) == :none
  end

  test "the entry keeps its slots, disabled slots and crafting ticks through a snapshot" do
    key = {3, 4}
    at = {3 * 128 + 5, 70, 4 * 128 + 9}
    {:ok, containers, entry} = Containers.create_owned(%Containers{}, key, at, :crafter)

    crafter =
      %{entry | slots: put_elem(entry.slots, 2, ItemStack.new("stick", 7)), ticks: 3}
      |> Crafter.set_slot_state(5, false)

    {:ok, containers, _} = Containers.replace_crafter(containers, at, entry.revision, crafter)
    {:ok, bytes} = Containers.encode(key, containers)
    assert {:ok, ^containers} = Containers.decode(bytes, key)
  end
end

defmodule Valimc.CrafterRegionTest do
  @moduledoc """
  Crafters in region owners (VMC-032c6e): a powered rising edge crafts four
  ticks later into the container in front, else out of the front; the block
  shows `crafting` for six ticks; the menu opens over the entry; breaking it
  spills the grid.
  """
  use ExUnit.Case, async: true
  alias Valimc.Blocks.Crafter
  alias Valimc.Data.Blocks, as: BlockRegistry
  alias Valimc.Protocol.ItemStack
  alias Valimc.TestScope
  alias Valimc.World.{ContainerClicks, Containers, Region}

  setup do
    nonce = System.unique_integer([:positive])
    a = {105_000 + rem(nonce, 3_333) * 3, 2330}
    base = Path.join(System.tmp_dir!(), "valimc-crafters-#{nonce}")

    TestScope.isolate([a],
      world_path: base,
      region_ticks: :manual,
      regionizer: false,
      cooking_simulation: true
    )

    on_exit(fn ->
      for {pid, _} <- Valimc.TestWorld.registered(a), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    {:ok, owner} = Valimc.TestWorld.owner(a)
    TestScope.simulate(owner, a)
    {ax, az} = a
    %{owner: owner, x: ax * 128, z: az * 128}
  end

  defp set(owner, edits) do
    {:ok, observed} = Region.observe_blocks(owner, Map.keys(edits))
    {:ok, _} = Region.set_blocks(owner, observed.fence, edits)
  end

  defp section(owner), do: Valimc.TestRegion.section(owner)
  defp entry(owner, at), do: section(owner).containers.entries[at]

  defp fill(owner, position, stacks) do
    Valimc.TestRegion.replace_section(owner, fn section ->
      {:ok, entry} = Containers.observe(section.containers, position)
      slots = List.to_tuple(Enum.take(stacks ++ List.duplicate(nil, 9), tuple_size(entry.slots)))

      {:ok, containers, _} =
        Containers.replace(section.containers, position, entry.revision, slots)

      %{section | containers: containers}
    end)
  end

  defp crafter(orientation),
    do:
      BlockRegistry.state("crafter", %{
        "orientation" => orientation,
        "triggered" => "false",
        "crafting" => "false"
      })

  defp entities(owner, kind),
    do: for({_, %{kind: ^kind} = e} <- section(owner).entities.store.entries, do: e)

  @planks ItemStack.new("oak_planks", 2)

  test "a pulse crafts into the chest in front, then out of the front", ctx do
    {x, z} = {ctx.x + 20, ctx.z + 20}
    {at, chest, power} = {{x, 65, z}, {x + 1, 65, z}, {x, 65, z - 1}}

    chest_state =
      BlockRegistry.state("chest", %{
        "facing" => "north",
        "type" => "single",
        "waterlogged" => "false"
      })

    set(ctx.owner, %{at => crafter("east_up"), chest => chest_state})
    assert %{kind: :crafter} = entry(ctx.owner, at)
    fill(ctx.owner, at, [@planks, @planks, nil, @planks, @planks])

    set(ctx.owner, %{power => BlockRegistry.default_state("redstone_block")})
    assert Crafter.triggered?(Valimc.TestBlocks.get(at))
    {:ok, _} = Region.step(ctx.owner, 5)

    assert hd(Tuple.to_list(entry(ctx.owner, chest).slots)) == ItemStack.new("crafting_table")
    assert elem(entry(ctx.owner, at).slots, 0) == ItemStack.new("oak_planks", 1)
    assert Crafter.crafting?(Valimc.TestBlocks.get(at))
    assert entities(ctx.owner, :item) == []

    # Its crafting ticks end six ticks later (the worker's batches, which
    # land a tick after they run); power off clears `triggered`.
    assert Enum.find(1..200, fn _ ->
             {:ok, _} = Region.step(ctx.owner, 1)
             Process.sleep(5)
             not Crafter.crafting?(Valimc.TestBlocks.get(at))
           end)

    assert entry(ctx.owner, at).ticks == 0
    set(ctx.owner, %{power => BlockRegistry.default_state("air")})
    refute Crafter.triggered?(Valimc.TestBlocks.get(at))

    # Without the chest the result leaves through the front.
    Valimc.TestRegion.replace_section(ctx.owner, fn section ->
      {:ok, entry} = Containers.observe(section.containers, chest)

      {:ok, containers, _} =
        Containers.replace(section.containers, chest, entry.revision, Tuple.duplicate(nil, 27))

      %{section | containers: containers}
    end)

    set(ctx.owner, %{chest => BlockRegistry.default_state("air")})
    set(ctx.owner, %{power => BlockRegistry.default_state("redstone_block")})
    {:ok, _} = Region.step(ctx.owner, 5)
    assert entry(ctx.owner, at).slots == Tuple.duplicate(nil, 9)
    assert [%{stack: table, entity: %{x: ix}}] = entities(ctx.owner, :item)
    assert table == ItemStack.new("crafting_table")
    assert_in_delta ix, x + 1.2, 0.01

    # An empty grid crafts nothing.
    set(ctx.owner, %{power => BlockRegistry.default_state("air")})
    set(ctx.owner, %{power => BlockRegistry.default_state("redstone_block")})
    {:ok, _} = Region.step(ctx.owner, 5)
    assert length(entities(ctx.owner, :item)) == 1
  end

  test "its menu opens over the entry, toggles slots and refuses disabled ones", ctx do
    {x, z} = {ctx.x + 60, ctx.z + 20}
    at = {x, 65, z}
    set(ctx.owner, %{at => crafter("north_up")})

    grant = %{
      kind: :open,
      mode: :survival,
      eye: {x + 0.5, 66.6, z - 1.5},
      hand: :main,
      secondary: false,
      main: false,
      off: false,
      yaw: 0.0,
      expires: Valimc.TestRegion.grant_expires(200)
    }

    assert {:crafter, _, %{kind: :crafter, slots: slots}} =
             Region.menu(ctx.owner, self(), at, grant)

    assert tuple_size(slots) == 9

    containers = section(ctx.owner).containers
    entry_revision = containers.entries[at].revision
    inventory = %Valimc.Menus.Inventory{carried: ItemStack.new("dirt", 4)}
    toggle = %{action: :slot_state, slot: 3, enabled: false}

    assert {:ok, containers, ^inventory, [], [], []} =
             ContainerClicks.apply(containers, at, inventory, toggle, {0.0, 0.0, 0.0})

    assert containers.entries[at].revision > entry_revision

    assert Crafter.disabled?(containers.entries[at].disabled, 3)

    # A click on the disabled slot places nothing; an enabled one takes it.
    place = fn slot -> %{action: :pickup, slot: slot, button: 0} end

    assert {:ok, same, %{carried: carried}, [], [], []} =
             ContainerClicks.apply(containers, at, inventory, place.(3), {0.0, 0.0, 0.0})

    assert carried == inventory.carried
    assert same.entries[at].slots == containers.entries[at].slots

    assert {:ok, placed, %{carried: nil}, [], [], []} =
             ContainerClicks.apply(containers, at, inventory, place.(4), {0.0, 0.0, 0.0})

    assert elem(placed.entries[at].slots, 4) == ItemStack.new("dirt", 4)

    {:ok, contents} =
      Valimc.Menus.Menu.contents(
        Valimc.Menus.Menu.crafter(placed.entries[at].disabled),
        placed.entries[at].slots,
        %Valimc.Menus.Inventory{}
      )

    assert length(contents) == 46
  end

  test "breaking it spills the grid", ctx do
    {x, z} = {ctx.x + 90, ctx.z + 20}
    at = {x, 65, z}
    set(ctx.owner, %{at => crafter("up_north")})
    fill(ctx.owner, at, [@planks, nil, ItemStack.new("stick", 5)])
    block = Valimc.TestBlocks.get(at)
    assert :ok = Region.mine_block(ctx.owner, at, %{at => {block, 0}}, [])
    assert entry(ctx.owner, at) == nil

    assert Enum.sort(for e <- entities(ctx.owner, :item), do: {e.stack.item_id, e.stack.count}) ==
             Enum.sort([{@planks.item_id, 2}, {ItemStack.new("stick").item_id, 5}])
  end
end
