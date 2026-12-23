defmodule Valimc.StoredContainersRegionTest do
  @moduledoc """
  Containers a template or an import left as compounds, in a section's owner
  (VMC-094): one ValiMC can hold is the section's from its load, one with a
  loot table rolls when a use, a break, a dispenser or a hopper reads it, and
  one with a lock stays as it is.
  """
  use ExUnit.Case, async: true
  alias Valimc.Data.Blocks, as: Registry
  alias Valimc.Protocol.{ItemStack, ItemTypes}
  alias Valimc.TestScope
  alias Valimc.World.{BlockEntities, Blocks, Region, RegionStorage}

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
      brewing: {at.(10, 70), "brewing_stand", %{"Items" => items.("splash_potion", 1)}},
      locked:
        {at.(12, 70), "chest",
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

    entities =
      for {_, {{x, y, z} = position, block, fields}} <- blocks, into: %{} do
        head = %{
          "id" => {:string, "minecraft:" <> block},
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

  defp use(ctx, {x, y, z} = at, held) do
    Region.menu(ctx.owner, self(), at, %{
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
    })
  end

  test "containers without loot are owned from the load; a locked one stays", ctx do
    assert entry(ctx, ctx.string).slots == {ItemStack.new("string", 3)}
    refute kept?(ctx, ctx.string)
    assert elem(entry(ctx, ctx.brewing).brewing.slots, 0).item_id == ItemTypes.id("splash_potion")

    # Nothing has read these yet.
    for at <- [ctx.pot, ctx.dispenser, ctx.chest] do
      assert entry(ctx, at) == nil
      assert kept?(ctx, at)
    end

    assert entry(ctx, ctx.locked) == nil and kept?(ctx, ctx.locked)
    refute :ok == Valimc.TestBlocks.remove(ctx.locked)

    :ok = Valimc.TestBlocks.remove(ctx.string)
    assert ItemStack.new("string", 3) in dropped(ctx)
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
