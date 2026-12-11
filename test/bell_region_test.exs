defmodule Valimc.BellRegionTest do
  @moduledoc """
  Bells in region owners (VMC-044e5): a player's proper hit rings one (its
  block event at the next tick's event phase), a hit on its top or a wrong
  side does not, a lever rings it on a rising edge only, and its block
  entity shakes in the section's bells for 50 ticks, keeps its cache 60 and
  is gone after, or with the bell. Which
  hits ring and what a ring does to villagers and raiders are
  `check_bells.exs`', `check_projectiles.exs`' and `check_village.exs`'.
  """
  use ExUnit.Case, async: true
  alias Valimc.Blocks.Bell
  alias Valimc.Data.Blocks, as: BlockRegistry
  alias Valimc.TestScope
  alias Valimc.World.Region

  setup do
    nonce = System.unique_integer([:positive])
    a = {93_000 + rem(nonce, 3_333) * 3, 2310}
    base = Path.join(System.tmp_dir!(), "valimc-bell-#{nonce}")
    TestScope.isolate([a], world_path: base, region_ticks: :manual, regionizer: false)

    on_exit(fn ->
      for {pid, _} <- Valimc.TestWorld.registered(a), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    {:ok, {pa, ea}} = Valimc.TestWorld.owner(a)
    TestScope.simulate({pa, ea}, a)
    {ax, az} = a
    %{owner: {pa, ea}, x: ax * 128, z: az * 128}
  end

  defp set(owner, edits) do
    {:ok, observed} = Region.observe_blocks(owner, Map.keys(edits))
    {:ok, _} = Region.set_blocks(owner, observed.fence, edits)
  end

  defp props(position), do: Map.new(BlockRegistry.properties(Valimc.TestBlocks.get(position)))

  defp state(name, props), do: BlockRegistry.state(name, props)

  defp strike(owner, {x, y, z} = position, face \\ nil, cursor \\ nil) do
    grant = %{
      kind: :open,
      mode: :survival,
      eye: {x + 0.5, y + 1.6, z - 1.5},
      hand: :main,
      secondary: false,
      main: false,
      off: false,
      yaw: 0.0,
      face: face,
      cursor: cursor,
      expires: Valimc.TestRegion.grant_expires(200)
    }

    Region.menu(owner, self(), position, grant)
  end

  defp bells(owner), do: Valimc.TestRegion.section(owner).bells

  defp steps(owner, count), do: {:ok, _} = Region.step(owner, count)

  test "a proper hit rings a bell; its top and its sides do not" do
    north = state("bell", %{"attachment" => "floor", "facing" => "north"})
    assert Bell.proper_hit?(north, 2, 0.5)
    assert Bell.proper_hit?(north, 3, Valimc.Data.Float32.round(0.8124))
    refute Bell.proper_hit?(north, 2, 0.8125)
    refute Bell.proper_hit?(north, 1, 0.5)
    refute Bell.proper_hit?(north, 4, 0.5)

    wall = state("bell", %{"attachment" => "single_wall", "facing" => "north"})
    assert Bell.proper_hit?(wall, 5, 0.2)
    refute Bell.proper_hit?(wall, 2, 0.2)

    ceiling = state("bell", %{"attachment" => "ceiling", "facing" => "east"})
    assert Enum.all?(2..5, &Bell.proper_hit?(ceiling, &1, 0.0))
    refute Bell.proper_hit?(ceiling, 0, 0.0)

    assert Bell.rings?(north, 2, {10.5, 64.5, 3.0}, {10, 64, 3})
    refute Bell.rings?(north, 2, {10.5, 64.9, 3.0}, {10, 64, 3})
    refute Bell.rings?(BlockRegistry.default_state("stone"), 2, {10.5, 64.5, 3.0}, {10, 64, 3})
  end

  # The test world's floor is at y 63.
  test "a player's proper hit rings the bell, which shakes for 50 ticks", ctx do
    {x, z} = {ctx.x + 20, ctx.z + 20}
    bell = {x, 64, z}
    set(ctx.owner, %{bell => state("bell", %{"attachment" => "floor", "facing" => "north"})})

    refute strike(ctx.owner, bell, 1, {0.5, 1.0, 0.5}) == :used
    refute strike(ctx.owner, bell, 4, {0.0, 0.5, 0.5}) == :used
    refute strike(ctx.owner, bell, 2, {0.5, 0.9, 0.0}) == :used
    assert {:ok, _} = Region.step(ctx.owner, 1)
    assert bells(ctx.owner) == %{}

    assert strike(ctx.owner, bell, 2, {0.5, 0.5, 0.0}) == :used
    # The ring is the block event the next tick's event phase runs.
    assert bells(ctx.owner) == %{}
    steps(ctx.owner, 1)
    assert {_, 1, true, false, 0, _} = bells(ctx.owner)[bell]
    steps(ctx.owner, 48)
    assert {_, 49, true, false, 0, _} = bells(ctx.owner)[bell]
    # Still, it keeps its cache until 60 ticks after its search; broken, it
    # is gone at once.
    steps(ctx.owner, 1)
    assert {2, 0, false, false, 0, []} = bells(ctx.owner)[bell]
    steps(ctx.owner, 10)
    assert {2, 0, false, false, 0, []} = bells(ctx.owner)[bell]
    set(ctx.owner, %{bell => BlockRegistry.default_state("air")})
    steps(ctx.owner, 1)
    assert bells(ctx.owner) == %{}
  end

  test "a lever rings a bell on a rising edge and powers it", ctx do
    {x, z} = {ctx.x + 40, ctx.z + 40}
    bell = {x, 64, z}
    lever = {x + 1, 64, z}

    set(ctx.owner, %{
      bell => state("bell", %{"attachment" => "floor", "facing" => "north"}),
      lever => state("lever", %{"face" => "floor", "facing" => "north"})
    })

    assert strike(ctx.owner, lever) == :used
    assert props(bell)["powered"] == "true"
    steps(ctx.owner, 1)
    assert {_, 1, true, false, 0, _} = bells(ctx.owner)[bell]
    steps(ctx.owner, 60)
    assert {1, 0, false, false, 0, _} = bells(ctx.owner)[bell]

    # A falling edge unpowers it without a ring: idle past its cache, it goes.
    assert strike(ctx.owner, lever) == :used
    assert props(bell)["powered"] == "false"
    steps(ctx.owner, 1)
    assert bells(ctx.owner) == %{}
  end
end
