defmodule Valimc.TrappedChestRegionTest do
  @moduledoc """
  Trapped chests in region owners (VMC-032c7): placing and joining, the chest
  menu, and the signal of as many as have it open, to what is beside it and
  through the block below it.
  """
  use ExUnit.Case, async: true
  alias Valimc.Blocks.Chest
  alias Valimc.Data.Blocks, as: Registry
  alias Valimc.TestScope
  alias Valimc.World.{BlockBatch, Region}

  setup do
    nonce = System.unique_integer([:positive])
    key = {93_000 + rem(nonce, 3_333) * 3, 2590}
    base = Path.join(System.tmp_dir!(), "valimc-trapped-chest-#{nonce}")

    TestScope.isolate(key,
      world_path: base,
      region_ticks: :manual,
      regionizer: false,
      random_tick_speed: 0
    )

    on_exit(fn ->
      for {pid, _} <- Valimc.TestWorld.registered(key), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    {:ok, {pid, _} = owner} = Valimc.TestWorld.item_owner(key)
    TestScope.simulate(owner, key)
    {rx, rz} = key
    %{owner: owner, pid: pid, x: rx * 128 + 20, z: rz * 128 + 20}
  end

  defp place(owner, target) do
    item = Valimc.Protocol.Data.item("trapped_chest")

    request = %{
      position: target,
      face: 1,
      cursor: {0.5, 1.0, 0.5},
      yaw: 0.0,
      pitch: 45.0,
      secondary: false
    }

    {:ok, %{values: values}} = Valimc.Blocks.Placement.target(item, 0, request)
    {:ok, writes} = Region.placement(owner, item, values, target)
    {:ok, observed} = Region.observe_blocks(owner, [target])
    {:ok, batch} = BlockBatch.prepare(Map.new(writes))
    {:ok, _} = Region.place_block(owner, observed.fence, batch, Valimc.TestRegion.grant_expires())
  end

  defp grant({x, y, z}, extra) do
    Map.merge(
      %{
        kind: :subscribe,
        menu: :chest,
        mode: :survival,
        eye: {x + 0.5, y + 1.6, z + 2.5},
        expires: Valimc.TestRegion.grant_expires(),
        hand: :main,
        secondary: false,
        main: false,
        off: false
      },
      extra
    )
  end

  # A viewer of its own process, which leaves when told.
  defp viewer(owner, at) do
    test = self()

    pid =
      spawn_link(fn ->
        ref = make_ref()
        send(test, {:viewing, Region.menu(owner, self(), at, grant(at, %{view_ref: ref}))})

        receive do
          :leave -> Region.unsubscribe_container(owner, self(), ref)
        end
      end)

    assert_receive {:viewing, {:chest, _, view}}
    {pid, view}
  end

  defp lit?(at), do: Map.new(Registry.properties(Valimc.TestBlocks.get(at)))["lit"] == "true"

  test "a joined trapped chest opens as one and gives a signal while it is open", ctx do
    left = {ctx.x, 65, ctx.z}
    right = {ctx.x + 1, 65, ctx.z}
    lamp = {ctx.x, 65, ctx.z - 1}
    wire = {ctx.x - 1, 64, ctx.z}
    stone = {ctx.x, 64, ctx.z}
    {:ok, observed} = Region.observe_blocks(ctx.owner, [stone, wire, lamp])
    dust = Registry.default_state("redstone_wire")

    {:ok, _} =
      Region.set_blocks(ctx.owner, observed.fence, %{
        stone => Registry.default_state("stone"),
        {ctx.x - 1, 63, ctx.z} => Registry.default_state("stone"),
        wire => dust,
        lamp => Registry.default_state("redstone_lamp")
      })

    for at <- [left, right], do: place(ctx.owner, at)
    assert Enum.map([left, right], &Chest.part(Valimc.TestBlocks.get(&1))) == ["left", "right"]
    refute lit?(lamp)

    power = fn -> Map.new(Registry.properties(Valimc.TestBlocks.get(wire)))["power"] end

    {first, view} = viewer(ctx.owner, right)
    assert view.rows == 6
    _ = :sys.get_state(ctx.pid)
    assert lit?(lamp)
    assert power.() == "1"

    {second, _} = viewer(ctx.owner, left)
    _ = :sys.get_state(ctx.pid)
    assert power.() == "2"

    for pid <- [first, second] do
      monitor = Process.monitor(pid)
      send(pid, :leave)
      assert_receive {:DOWN, ^monitor, _, _, _}
    end

    _ = :sys.get_state(ctx.pid)
    assert power.() == "0"

    # A lamp goes out four ticks after its power.
    {:ok, _} = Region.step(ctx.owner, 6)
    refute lit?(lamp)
  end
end
