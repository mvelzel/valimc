defmodule Valimc.MapsTest do
  @moduledoc """
  The owner of maps and their files, and what crafting makes of them
  (VMC-051d1). Colours and marks are compared with vanilla by
  `scripts/check_map_draw.exs` and `scripts/check_map_marks.exs`.
  """
  use ExUnit.Case, async: true
  alias Valimc.Menus.{Click, Crafting, Inventory, MapItems, Menu}
  alias Valimc.Protocol.ItemStack
  alias Valimc.World.Maps
  alias Valimc.Blocks.Loot
  alias Valimc.World.Maps.{Explorer, MapData, MapFiles, MapIds, MapShard}

  @world "minecraft:overworld"

  setup do
    base = Path.join(System.tmp_dir!(), "valimc-maps-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(base) end)
    %{base: base, dir: MapFiles.dir(base)}
  end

  defp stack(id, count \\ 1),
    do: %{ItemStack.new("filled_map", count) | components: %{"minecraft:map_id" => id}}

  defp drawn(map), do: %{map | colours: :binary.copy(<<4, 8>>, 8192)}

  test "a map and the last id survive in vanilla's files, an import and an export", ctx do
    map =
      MapData.fresh(@world, 1000, -70, 2, unlimited: true)
      |> drawn()
      |> MapData.put_banner({900, 70, -100}, {"red", {:string, "Here"}}, {900.5, -99.5})
      |> MapData.put_frame({910, 70, -100}, 90, 12)

    assert MapFiles.last_id(ctx.dir) == -1
    :ok = MapFiles.write(ctx.dir, 7, map)
    # Without its own file, no id a map already has is given out.
    assert MapFiles.last_id(ctx.dir) == 7
    :ok = MapFiles.write_last_id(ctx.dir, 9)

    vanilla = ctx.base <> "/vanilla"
    :ok = MapFiles.export_files(ctx.base, vanilla)
    assert File.exists?(vanilla <> "/data/minecraft/maps/7.dat")
    File.write!(vanilla <> "/data/minecraft/maps/8.dat", "broken")

    other = ctx.base <> "/other"
    :ok = MapFiles.import_files(vanilla, other)
    dir = MapFiles.dir(other)
    assert MapFiles.last_id(dir) == 9
    assert MapFiles.ids(dir) == [7]
    assert {:ok, read} = MapFiles.read(dir, 7)
    assert MapData.to_tag(read) == MapData.to_tag(map)
    assert length(MapData.shown(read)) == 2
    assert MapFiles.read(dir, 8) == :none

    # A world without maps leaves nothing.
    assert MapFiles.import_files(ctx.base <> "/none", ctx.base <> "/empty") == :ok
    refute File.exists?(ctx.base <> "/empty")
  end

  test "ids are reserved ahead and never given out twice", ctx do
    counters = :atomics.new(2, signed: true)
    :atomics.put(counters, 1, 4)
    :atomics.put(counters, 2, 3)
    state = %{dir: ctx.dir, counters: counters}

    {:reply, :ok, state} = MapIds.handle_call({:reserve, 4}, self(), state)
    assert MapFiles.last_id(ctx.dir) == 68
    # Far from the end nothing is written.
    :atomics.put(counters, 1, 20)
    {:noreply, state} = MapIds.handle_cast({:reserve, 20}, state)
    assert MapFiles.last_id(ctx.dir) == 68
    :atomics.put(counters, 1, 50)
    {:noreply, state} = MapIds.handle_cast({:reserve, 50}, state)
    assert MapFiles.last_id(ctx.dir) == 114
    # A clean stop wastes none.
    MapIds.terminate(:shutdown, state)
    assert MapFiles.last_id(ctx.dir) == 50
  end

  test "a shard writes changed maps, forgets idle ones and reads them again", ctx do
    id = 1_000_000_000 + System.unique_integer([:positive])
    map = drawn(MapData.fresh(@world, 0, 0, 0))
    {:ok, state} = MapShard.init(dir: ctx.dir, index: -1)
    {:noreply, state} = MapShard.handle_cast({:new, id, map}, state)
    assert state.writes.timer != nil

    {:noreply, state} = MapShard.handle_info(:delayed_write, state)
    # What changes while the task writes is written after it.
    changed = %{map | locked: true}
    {:noreply, state} = MapShard.handle_cast({:new, id, changed}, state)
    assert_receive {ref, :ok} = done when is_reference(ref), 10_000
    assert {:ok, ^map} = MapFiles.read(ctx.dir, id)
    {:noreply, state} = MapShard.handle_info(done, state)
    assert state.writes.timer != nil

    # Not forgotten before it is on disk.
    state = put_in(state.used[id], System.monotonic_time(:millisecond) - 100_000)
    {:noreply, state} = MapShard.handle_info(:forget, state)
    assert is_map_key(state.maps, id)
    {:reply, :ok, state} = MapShard.handle_call(:flush, self(), state)
    {:noreply, state} = MapShard.handle_info(:forget, state)
    assert state.maps == %{}

    {:reply, header, state} = MapShard.handle_call({:header, id}, self(), state)
    assert header == MapData.header(changed)
    {:reply, ^changed, state} = MapShard.handle_call({:data, id}, self(), state)
    assert {:reply, nil, _} = MapShard.handle_call({:header, id + 1}, self(), state)
    Maps.unpublish(id)
  end

  # VMC-051d3.
  test "banners and frames are on a map within its area, up to its limit" do
    map = MapData.fresh(@world, 0, 0, 0)
    red = {"red", nil}
    on = MapData.toggle_banner(map, {10, 70, 10}, red)
    assert [_] = MapData.shown(on)
    assert MapData.toggle_banner(on, {10, 70, 10}, red).banners == %{}
    # Another banner in its place takes its mark.
    assert MapData.toggle_banner(on, {10, 70, 10}, {"blue", nil}).banners[{10, 70, 10}] ==
             {"blue", nil}

    refute MapData.inside?(map, {900.5, 10.5})

    # The marks of a frame that hangs elsewhere now stay.
    framed = MapData.put_frame(map, {1, 70, 1}, 90, 12)
    assert MapData.drop_frame(framed, {1, 70, 1}, 12).frames == %{}
    assert MapData.drop_frame(framed, {1, 70, 1}, 13).frames == framed.frames
  end

  # VMC-051d4.
  test "a table's explorer map gets a map of its own, once its structure is found" do
    table = "minecraft:chests/shipwreck_map"
    seed = 5
    assert {:locate, tag, radius, false} = Loot.fill(table, seed, {0, 64, 0}, structures: [])
    assert is_binary(tag) and radius > 0

    {:ok, slots, _} = Loot.fill(table, seed, {0, 64, 0}, structures: [{tag, {5000, 64, -300}}])
    filled = ItemStack.new("buried_treasure_map").item_id
    uncharted = slots |> Tuple.to_list() |> Enum.find(&(&1 && &1.item_id == filled))
    assert Maps.header(uncharted.components["minecraft:map_id"]) == nil
    charted = slots |> Explorer.chart(:overworld) |> Tuple.to_list()
    map = Enum.find(charted, &(&1 && &1.item_id == filled))
    id = map.components["minecraft:map_id"]
    assert id != uncharted.components["minecraft:map_id"]
    assert %{dimension: @world, scale: scale, x: x, z: z} = Maps.header(id)
    reach = Bitwise.bsl(64, scale)
    assert abs(5000 - x) <= reach and abs(-300 - z) <= reach

    # Nothing to find: this table then leaves the map out.
    {:ok, slots, _} = Loot.fill(table, seed, {0, 64, 0})
    refute Enum.any?(Tuple.to_list(slots), &(&1 && &1.item_id == filled))
  end

  test "an explorer map shows the outline of land and water" do
    {:ok, state} = Valimc.Worldgen.new(11, @world)
    {:ok, colours} = Explorer.render(state, @world, {0, 0}, 4, 63)
    assert byte_size(colours) == 16_384
    # Orange water and brown land (map colours 15 and 26), and pixels left alone.
    assert colours |> :binary.bin_to_list() |> MapSet.new(&div(&1, 4)) == MapSet.new([0, 15, 26])

    # The nether has no water; the flat test world has no generator.
    assert Explorer.outline(:the_nether, {0, 0}, 4) == :binary.copy(<<0>>, 16_384)
    assert Explorer.outline(:overworld, {0, 0}, 4) == nil
  end

  test "maps are copied and made larger in the crafting grid" do
    id = Maps.create(MapData.fresh(@world, 10, 10, 0))
    map = stack(id)
    empty = ItemStack.new("map", 3)
    paper = ItemStack.new("paper", 2)

    assert {:ok, "minecraft:map_cloning", copies} = Crafting.recipe([empty, nil, map, empty])
    assert copies == stack(id, 3)
    assert Crafting.recipe([map, empty, map, nil]) == :none
    assert Crafting.recipe([map, paper, empty, nil]) == :none

    ring = fn middle -> List.replace_at(List.duplicate(paper, 9), 4, middle) end
    assert {:ok, "minecraft:map_extending", larger} = Crafting.recipe(ring.(map))
    assert larger.components["minecraft:map_post_processing"] == "scale"
    assert {:ok, _} = ItemStack.decode(IO.iodata_to_binary(ItemStack.encode(larger)))

    # A stranger to the world, one of full size, and an explorer map.
    assert Crafting.recipe(ring.(stack(2_000_000_000))) == :none
    full = Maps.create(MapData.fresh(@world, 10, 10, 4))
    assert Crafting.recipe(ring.(stack(full))) == :none

    explorer = %{ItemStack.new("woodland_mansion_map") | components: map.components}
    assert Crafting.recipe(ring.(explorer)) == :none
    assert {:ok, "minecraft:map_cloning", _} = Crafting.recipe([explorer, empty, nil, nil])

    # Each one taken is a map of its own.
    cells = List.to_tuple(ring.(stack(id, 2)))
    inventory = %{Inventory.new() | table_inputs: cells}

    assert {:ok, nil, inventory, []} =
             Click.plan(Menu.table(), nil, inventory, :quick_move, 0, 0)

    taken = for {slot, %{} = stack} <- inventory.slots, slot in 9..44, do: stack
    assert [first, second] = taken
    ids = Enum.map(taken, &MapItems.id/1)
    assert first == stack(hd(ids)) and second == stack(List.last(ids))
    assert length(Enum.uniq([id | ids])) == 3

    for id <- ids, do: assert(%{scale: 1, x: 64, z: 64, locked: false} = Maps.header(id))
    assert Maps.data(hd(ids)).colours == :binary.copy(<<0>>, 16_384)

    # A lock keeps the colours, on a map that no longer changes.
    :ok = Maps.put(id, drawn(Maps.data(id)))
    locked = MapItems.taken(MapItems.pending(map, :lock))
    assert Maps.header(MapItems.id(locked)).locked
    assert Maps.data(MapItems.id(locked)).colours == Maps.data(id).colours
  end
end
