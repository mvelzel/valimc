defmodule Valimc.FluidRegionTest do
  @moduledoc """
  Water and lava in region owners (VMC-031a): fluid ticks are scheduled ticks
  the block rules run, across section lines inside a group; a fluid tick that
  would read past its group waits; generated chunks' post-processing marks
  settle when the chunk first ticks. Fire (VMC-031c) spreads and waits the
  same way. Flow and fire themselves are `check_fluids.exs`'s.
  """
  use ExUnit.Case, async: true
  alias Valimc.Data.Blocks, as: BlockRegistry
  alias Valimc.TestScope
  alias Valimc.World.{Region, ScheduledTicks}

  setup do
    nonce = System.unique_integer([:positive])
    a = {93_000 + rem(nonce, 3_333) * 3, 2100}
    b = {elem(a, 0) + 1, 2100}
    base = Path.join(System.tmp_dir!(), "valimc-fluids-#{nonce}")
    TestScope.isolate([a, b], world_path: base, region_ticks: :manual, regionizer: false)

    on_exit(fn ->
      for key <- [a, b],
          {pid, _} <- Valimc.TestWorld.registered(key),
          do: TestScope.kill(pid)

      File.rm_rf(base)
    end)

    {:ok, {pa, ea}} = Valimc.TestWorld.owner(a)
    {:ok, {pb, eb}} = Valimc.TestWorld.owner(b)
    TestScope.simulate({pa, ea}, a)
    TestScope.simulate({pb, eb}, b)
    %{a: a, b: b, pa: pa, ea: ea, pb: pb, eb: eb}
  end

  defp set(owner, edits) do
    {:ok, observed} = Region.observe_blocks(owner, Map.keys(edits))
    {:ok, _} = Region.set_blocks(owner, observed.fence, edits)
  end

  defp block(position),
    do: BlockRegistry.name(BlockRegistry.block_id(Valimc.TestBlocks.get(position)))

  defp level(position),
    do: Map.new(BlockRegistry.properties(Valimc.TestBlocks.get(position)))["level"]

  test "water waits at its group's edge and flows across the section line once the groups merge",
       ctx do
    water = BlockRegistry.default_state("water")
    {ax, z} = ctx.a
    edge = (ax + 1) * 128
    # The test world's floor is at y 63.
    source = {edge - 1, 64, z * 128 + 9}
    set({ctx.pa, ctx.ea}, %{source => water})
    assert {:ok, _} = Region.step({ctx.pa, ctx.ea}, 12)
    # Its ticks read section b, another group's: they wait.
    assert block({edge - 2, 64, z * 128 + 9}) == "air"
    assert block({edge, 64, z * 128 + 9}) == "air"

    {:ok, [_]} = Region.hand_over(ctx.pb, ctx.pa)

    Valimc.TestWait.until(fn ->
      match?({pid, _, _} when pid == ctx.pa, Valimc.TestWorld.lookup(ctx.b))
    end)

    assert {:ok, _} = Region.step({ctx.pa, ctx.ea}, 12)
    # One group: the water spreads into b as into a, a level lower each cell.
    assert {block({edge, 64, z * 128 + 9}), level({edge, 64, z * 128 + 9})} == {"water", "1"}

    assert {block({edge - 2, 64, z * 128 + 9}), level({edge - 2, 64, z * 128 + 9})} ==
             {"water", "1"}

    assert level({edge + 1, 64, z * 128 + 9}) == "2"
  end

  test "lava meeting water makes obsidian from a source and cobblestone from flowing lava", ctx do
    {ax, z} = ctx.a
    {x, y, z} = {ax * 128 + 40, 64, z * 128 + 40}
    lava = BlockRegistry.default_state("lava")
    set({ctx.pa, ctx.ea}, %{{x, y, z} => lava})
    set({ctx.pa, ctx.ea}, %{{x + 1, y, z} => BlockRegistry.default_state("water")})
    assert block({x, y, z}) == "obsidian"

    # Flowing lava beside water hardens to cobblestone.
    flowing = BlockRegistry.state("lava", %{"level" => "2"})
    set({ctx.pa, ctx.ea}, %{{x + 1, y, z + 1} => flowing})
    assert block({x + 1, y, z + 1}) == "cobblestone"
  end

  test "a generated chunk's post-processing marks settle when it first ticks", ctx do
    {ax, z} = ctx.a
    position = {ax * 128 + 72, 64, z * 128 + 72}
    chunk = Valimc.Data.Grid.chunk_key(ax * 128 + 72, z * 128 + 72)
    set({ctx.pa, ctx.ea}, %{position => BlockRegistry.default_state("water")})

    # As generation leaves it: a source without its tick, marked.
    :ok =
      Valimc.TestRegion.replace_section({ctx.pa, ctx.ea}, fn s ->
        ticks = %{ScheduledTicks.new() | dirty: %{chunk => true}}
        %{s | scheduled_ticks: ticks, post: %{chunk => {[position], []}}}
      end)

    assert {:ok, _} = Region.step({ctx.pa, ctx.ea})
    assert Valimc.TestRegion.section({ctx.pa, ctx.ea}).post == %{}
    # The mark's tick spread it at once.
    {x, y, z} = position
    assert {block({x + 1, y, z}), level({x + 1, y, z})} == {"water", "1"}
  end

  test "water over a magma block fills with a dragging bubble column", ctx do
    {ax, z} = ctx.a
    {x, z} = {ax * 128 + 100, z * 128 + 100}
    water = BlockRegistry.default_state("water")
    set({ctx.pa, ctx.ea}, Map.new(64..66, &{{x, &1, z}, water}))
    set({ctx.pa, ctx.ea}, %{{x, 63, z} => BlockRegistry.default_state("magma_block")})
    assert {:ok, _} = Region.step({ctx.pa, ctx.ea}, 25)

    assert for(y <- 64..66, do: Valimc.TestBlocks.get({x, y, z})) ==
             List.duplicate(BlockRegistry.state("bubble_column", %{"drag" => "true"}), 3)
  end

  describe "fire anywhere" do
    setup do
      :persistent_term.put({Valimc.World.GameRules, :fire_spread_radius_around_player}, -1)

      on_exit(fn ->
        :persistent_term.erase({Valimc.World.GameRules, :fire_spread_radius_around_player})
      end)
    end

    test "lava lights what it can burn", ctx do
      {ax, z} = ctx.a
      {x, z} = {ax * 128 + 20, z * 128 + 100}
      planks = BlockRegistry.default_state("oak_planks")

      # A pit of lava ringed by planks.
      ring =
        for dx <- -2..2,
            dz <- -2..2,
            abs(dx) == 2 or abs(dz) == 2,
            do: {{x + dx, 64, z + dz}, planks}

      set({ctx.pa, ctx.ea}, Map.new([{{x, 64, z}, BlockRegistry.default_state("lava")} | ring]))

      :ok =
        Valimc.TestRegion.replace_section({ctx.pa, ctx.ea}, fn s ->
          %{s | random_tick_speed: 4096}
        end)

      step_until({ctx.pa, ctx.ea}, 200, fn ->
        Enum.any?(
          for(dx <- -3..3, dz <- -3..3, y <- 64..66, do: {x + dx, y, z + dz}),
          &(block(&1) == "fire")
        )
      end)
    end

    test "a fire waits at its group's edge and burns on across the section line once they merge",
         ctx do
      {ax, z} = ctx.a
      {edge, z} = {(ax + 1) * 128, z * 128 + 20}
      # Endless fire on netherrack beside a's last wool and b's first.
      wool = BlockRegistry.default_state("white_wool")
      netherrack = BlockRegistry.default_state("netherrack")
      set({ctx.pa, ctx.ea}, %{{edge - 1, 63, z} => netherrack, {edge - 2, 64, z} => wool})
      set({ctx.pb, ctx.eb}, %{{edge, 64, z} => wool})
      assert {:ok, 1} = Region.bucket({ctx.pa, ctx.ea}, {:ignite, {edge - 1, 64, z}})
      wool? = fn -> for x <- [edge - 2, edge], do: block({x, 64, z}) == "white_wool" end
      assert {:ok, _} = Region.step({ctx.pa, ctx.ea}, 400)
      assert wool?.() == [true, true]

      {:ok, [_]} = Region.hand_over(ctx.pb, ctx.pa)

      Valimc.TestWait.until(fn ->
        match?({pid, _, _} when pid == ctx.pa, Valimc.TestWorld.lookup(ctx.b))
      end)

      step_until({ctx.pa, ctx.ea}, 4000, fn -> wool?.() == [false, false] end)
    end

    test "a burnt lectern drops its book", ctx do
      {ax, z} = ctx.a
      {x, _, z} = at = {ax * 128 + 40, 64, z * 128 + 60}
      book = Valimc.Protocol.ItemStack.new("written_book")

      sides = for {dx, dz} <- [{1, 0}, {-1, 0}, {0, 1}, {0, -1}], do: {x + dx, z + dz}

      # Netherrack keeps the fires beside it alight.
      netherrack = BlockRegistry.default_state("netherrack")

      set(
        {ctx.pa, ctx.ea},
        Map.new([
          {at, BlockRegistry.state("lectern", %{"has_book" => "true"})}
          | for({sx, sz} <- sides, do: {{sx, 63, sz}, netherrack})
        ])
      )

      :ok =
        Valimc.TestRegion.replace_section({ctx.pa, ctx.ea}, fn s ->
          entry = %{s.containers.entries[at] | slots: {book}}
          %{s | containers: %{s.containers | entries: Map.put(s.containers.entries, at, entry)}}
        end)

      for {sx, sz} <- sides,
          do: assert({:ok, 1} = Region.bucket({ctx.pa, ctx.ea}, {:ignite, {sx, 64, sz}}))

      step_until({ctx.pa, ctx.ea}, 8000, fn -> block(at) != "lectern" end)
      section = Valimc.TestRegion.section({ctx.pa, ctx.ea})
      refute Map.has_key?(section.containers.entries, at)
      assert [%{stack: ^book}] = Valimc.Entity.Store.records(section.entities.store)
    end
  end

  test "fire set in an obsidian frame opens its portal, which goes out with its frame", ctx do
    {ax, z} = ctx.a
    {x, z} = {ax * 128 + 80, z * 128 + 30}

    frame =
      for dx <- 0..3, y <- 64..68, dx in [0, 3] or y in [64, 68], do: {x + dx, y, z}

    obsidian = BlockRegistry.default_state("obsidian")
    set({ctx.pa, ctx.ea}, Map.new(frame, &{&1, obsidian}))
    inside = for dx <- 1..2, y <- 65..67, do: {x + dx, y, z}
    assert {:ok, 1} = Region.bucket({ctx.pa, ctx.ea}, {:ignite, {x + 1, 65, z}})
    assert Enum.all?(inside, &(block(&1) == "nether_portal"))
    set({ctx.pa, ctx.ea}, %{{x, 66, z} => BlockRegistry.default_state("air")})
    assert Enum.all?(inside, &(block(&1) == "air"))
  end

  defp step_until(owner, ticks, done) do
    assert Enum.any?(1..div(ticks, 20), fn _ ->
             {:ok, _} = Region.step(owner, 20)
             done.()
           end)
  end
end
