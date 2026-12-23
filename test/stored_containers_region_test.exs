defmodule Valimc.StoredContainersRegionTest do
  @moduledoc """
  Containers a template or an import left as compounds, in a section's owner
  (VMC-094): one ValiMC can hold is the section's from its load, one with a
  loot table rolls when a use, a break, a dispenser or a hopper reads it.
  Explosions spill them (VMC-095).
  """
  use ExUnit.Case, async: true
  alias Valimc.Data.Blocks, as: Registry
  alias Valimc.Protocol.{ItemStack, ItemTypes}
  alias Valimc.TestScope
  alias Valimc.World.{BlockEntities, Blocks, Region, RegionStorage}
  alias Valimc.World.Section.BlockData

  @corridor "minecraft:pots/trial_chambers/corridor"

  setup do
    nonce = System.unique_integer([:positive])
    key = {91_000 + rem(nonce, 3_333) * 3, -1750}
    base = Path.join(System.tmp_dir!(), "valimc-stored-#{nonce}")
    TestScope.isolate(key, world_path: base, region_ticks: :manual, regionizer: false)

    on_exit(fn ->
      for {pid, _} <- Valimc.TestWorld.registered(key), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    {rx, rz} = key
    size = Valimc.Data.Grid.region_size()
    {cx, cz} = chunk = {rx * size + 1, rz * size + 2}
    at = fn dx, y -> {cx * 16 + dx, y, cz * 16 + 4} end

    sherds =
      {:compound,
       %{
         "back" => {:compound, %{"id" => {:string, "minecraft:flow_pottery_sherd"}}},
         "left" => {:compound, %{"id" => {:string, "minecraft:brick"}}}
       }}

    items = fn name, count ->
      Valimc.Data.NBT.list([
        {:compound,
         %{
           "Slot" => {:byte, 0},
           "id" => {:string, "minecraft:" <> name},
           "count" => {:int, count}
         }}
      ])
    end

    loot = fn table -> %{"LootTable" => {:string, table}, "LootTableSeed" => {:long, 42}} end
    hopper = Registry.state("hopper", %{"facing" => "down", "enabled" => "true"})

    blocks = %{
      pot: {at.(1, 70), "decorated_pot", Map.put(loot.(@corridor), "sherds", sherds)},
      string: {at.(3, 70), "decorated_pot", %{"item" => stack_tag("string", 3)}},
      dispenser: {at.(5, 70), "dispenser", loot.("minecraft:dispensers/trial_chambers/chamber")},
      chest: {at.(8, 71), "chest", loot.("minecraft:chests/simple_dungeon")},
      shipwreck: {at.(10, 74), "chest", loot.("minecraft:chests/shipwreck_map")},
      brewing: {at.(10, 70), "brewing_stand", %{"Items" => items.("splash_potion", 1)}},
      spawner: {at.(14, 70), "spawner", %{"Delay" => {:short, 20}}},
      sign: {at.(14, 72), "oak_sign", %{"is_waxed" => {:byte, 1}}},
      locked:
        {at.(12, 90), "chest",
         %{"Items" => items.("stone", 1), "lock" => {:compound, %{"items" => {:string, "stick"}}}}}
    }

    {:ok, store} = Blocks.new(key)

    :ok =
      Blocks.put(
        store,
        for(
          {_, {position, block, _}} <- blocks,
          into: %{at.(8, 70) => hopper},
          do: {position, Registry.default_state(block)}
        )
      )

    {:ok, image} = Blocks.column_image(store, chunk)

    ids = %{"spawner" => "minecraft:mob_spawner", "oak_sign" => "minecraft:sign"}

    entities =
      for {_, {{x, y, z} = position, block, fields}} <- blocks, into: %{} do
        head = %{
          "id" => {:string, Map.get(ids, block, "minecraft:" <> block)},
          "x" => {:int, x},
          "y" => {:int, y},
          "z" => {:int, z}
        }

        {:ok, nbt} = BlockEntities.encode_nbt({:compound, Map.merge(fields, head)})
        type = Valimc.Blocks.BlockEntityTypes.type_id(Registry.default_state(block))
        {position, {type, nbt}}
      end

    :ok =
      RegionStorage.import(base, :overworld, key, %{
        columns: %{chunk => image},
        block_entities: entities
      })

    {:ok, owner} = Valimc.TestWorld.owner(key)

    Map.merge(
      %{owner: owner, hopper: at.(8, 70), key: key},
      Map.new(blocks, fn {name, {position, _, _}} -> {name, position} end)
    )
  end

  defp stack_tag(name, count),
    do: {:compound, %{"id" => {:string, "minecraft:" <> name}, "count" => {:int, count}}}

  defp section(ctx), do: Valimc.TestRegion.section(ctx.owner)
  defp entry(ctx, at), do: section(ctx).containers.entries[at]
  defp kept?(ctx, at), do: is_map_key(section(ctx).block_entities.entries, at)

  defp dropped(ctx) do
    for {_, %{kind: :item, stack: stack}} <- section(ctx).entities.store.entries, do: stack
  end

  defp set(ctx, edits) do
    {:ok, observed} = Region.observe_blocks(ctx.owner, Map.keys(edits))
    {:ok, _} = Region.set_blocks(ctx.owner, observed.fence, edits)
  end

  defp use(ctx, {x, y, z} = at, held, more \\ %{}) do
    grant = %{
      kind: :open,
      mode: :survival,
      eye: {x + 0.5, y + 1.6, z + 2.5},
      expires: Valimc.TestRegion.grant_expires(),
      hand: :main,
      secondary: false,
      main: held != nil,
      off: false,
      item: held && held.item_id,
      held: held
    }

    Region.menu(ctx.owner, self(), at, Map.merge(grant, more))
  end

  test "containers without loot are owned from the load, a locked one too", ctx do
    assert entry(ctx, ctx.string).slots == {ItemStack.new("string", 3)}
    refute kept?(ctx, ctx.string)
    assert elem(entry(ctx, ctx.brewing).brewing.slots, 0).item_id == ItemTypes.id("splash_potion")

    # Nothing has read these yet.
    for at <- [ctx.pot, ctx.dispenser, ctx.chest] do
      assert entry(ctx, at) == nil
      assert kept?(ctx, at)
    end

    assert %{lock: _} = entry(ctx, ctx.locked)
    refute kept?(ctx, ctx.locked)
    :ok = Valimc.TestBlocks.remove(ctx.locked)
    assert ItemStack.new("stone") in dropped(ctx)

    :ok = Valimc.TestBlocks.remove(ctx.string)
    assert ItemStack.new("string", 3) in dropped(ctx)
  end

  test "a spawner and a sign break, and their data goes with them", ctx do
    for at <- [ctx.spawner, ctx.sign] do
      assert kept?(ctx, at)
      assert :ok == Valimc.TestBlocks.remove(at)
      refute kept?(ctx, at)
    end
  end

  test "an explosion spills containers, a locked one too, and keeps a box's contents", ctx do
    TestScope.simulate(ctx.owner, ctx.key)
    {x, y, z} = ctx.locked
    {box, bed, chest} = {{x - 1, y + 1, z}, {x + 1, y, z}, {x, y, z - 1}}

    set(ctx, %{
      box => Registry.default_state("shulker_box"),
      bed => Registry.default_state("bell"),
      chest => Registry.default_state("chest")
    })

    Valimc.TestRegion.replace_section(ctx.owner, fn section ->
      containers =
        for {at, stack} <- [{box, ItemStack.new("diamond", 3)}, {chest, ItemStack.new("dirt", 9)}],
            reduce: section.containers do
          containers ->
            %{revision: revision} = containers.entries[at]
            slots = put_elem(Tuple.duplicate(nil, 27), 5, stack)

            {:ok, containers, _} =
              Valimc.World.Containers.replace(containers, at, revision, slots)

            containers
        end

      %{section | containers: containers}
    end)

    blast = %Valimc.World.Explosion{
      center: {x + 0.5, y + 1.5, z + 0.5},
      radius: 4.0,
      decay: false
    }

    {pid, epoch} = ctx.owner
    send(pid, {:resource, epoch, {:explode, blast}})
    air = Registry.default_state("air")
    Valimc.TestWait.until(fn -> Valimc.TestBlocks.get(chest) == air end)

    assert Valimc.TestBlocks.get(box) == air and Valimc.TestBlocks.get(bed) == air
    assert Valimc.TestBlocks.get(ctx.locked) == air and not kept?(ctx, ctx.locked)
    assert Map.take(section(ctx).containers.entries, [box, chest]) == %{}

    stacks = dropped(ctx)
    assert count(stacks, "dirt") == 9
    # The chests' own items, the bell's, and one box with its diamonds.
    assert count(stacks, "stone") == 1
    assert count(stacks, "chest") == 2 and count(stacks, "bell") == 1
    assert count(stacks, "diamond") == 0
    assert [box] = Enum.filter(stacks, &(&1.item_id == ItemTypes.id("shulker_box")))
    assert %{"minecraft:container" => held} = box.components
    assert ItemStack.new("diamond", 3) in held
  end

  test "a locked chest rolls its loot for its key alone (VMC-051f2)", ctx do
    lock = {:compound, %{"items" => {:string, "stick"}}}

    Valimc.TestRegion.replace_section(ctx.owner, fn section ->
      {:compound, fields} = BlockData.tag(section, ctx.chest)
      tag = {:compound, Map.put(fields, "lock", lock)}
      {:ok, section} = BlockData.replace(section, ctx.chest, tag)
      section
    end)

    assert {:locked, _, _, _} = use(ctx, ctx.chest, nil)
    assert kept?(ctx, ctx.chest)
    key = ItemStack.new("stick")
    assert {:chest, _, %{slots: slots}} = use(ctx, ctx.chest, key, %{key: key})
    assert Enum.any?(Tuple.to_list(slots))
    assert %{lock: _} = entry(ctx, ctx.chest)
  end

  defp count(stacks, name) do
    id = ItemTypes.id(name)
    for(%{item_id: ^id, count: count} <- stacks, do: count) |> Enum.sum()
  end

  test "a trial chamber's pot rolls once, when used or broken, and keeps its sherds", ctx do
    {:ok, {rolled}, _} = Valimc.Blocks.Loot.fill(@corridor, 42, ctx.pot, size: 1)
    assert rolled != nil

    # A use of another item wobbles it, having read what it holds.
    assert :used = use(ctx, ctx.pot, ItemStack.new("dirt", 1))
    assert %{slots: {^rolled}, sides: {back, left, nil, nil}} = entry(ctx, ctx.pot)
    assert back == ItemStack.new("flow_pottery_sherd") and left == ItemStack.new("brick")
    refute kept?(ctx, ctx.pot)

    :ok = Valimc.TestBlocks.remove(ctx.pot)
    assert rolled in dropped(ctx)
  end

  test "a trial chamber's dispenser rolls when it fires", ctx do
    {x, y, z} = ctx.dispenser
    TestScope.simulate(ctx.owner, ctx.key)
    set(ctx, %{{x, y + 1, z} => Registry.default_state("redstone_block")})
    {:ok, _} = Region.step(ctx.owner, 5)
    refute kept?(ctx, ctx.dispenser)
    assert %{kind: :dispenser, slots: slots} = entry(ctx, ctx.dispenser)
    assert tuple_size(slots) == 9
  end

  # VMC-051d4. A flat world has no structures, and this table then has no map.
  test "a chest whose map leads to a structure opens once that was searched for", ctx do
    luck = fn at -> use(ctx, at, nil, %{luck: 0.0, use: :again}) end
    assert luck.(ctx.shipwreck) == :searching
    assert_receive message, 10_000
    assert inspect(message) =~ "loot_ready"
    assert {:chest, _, %{slots: slots}} = luck.(ctx.shipwreck)
    refute kept?(ctx, ctx.shipwreck)
    assert Enum.any?(Tuple.to_list(slots))
    assert section(ctx).loot_waiting == %{}
  end

  test "a hopper rolls the chest above it and takes from it", ctx do
    TestScope.simulate(ctx.owner, ctx.key)
    # The import had no compound for the hopper; writing it anew gives its entry.
    set(ctx, %{ctx.hopper => Registry.default_state("air")})

    set(ctx, %{
      ctx.hopper => Registry.state("hopper", %{"facing" => "down", "enabled" => "true"})
    })

    {:ok, _} = Region.step(ctx.owner, 2)
    refute kept?(ctx, ctx.chest)
    assert %{slots: slots} = entry(ctx, ctx.hopper)
    assert Enum.any?(Tuple.to_list(slots))
  end
end
