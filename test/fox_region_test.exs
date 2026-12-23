defmodule Valimc.FoxRegionTest do
  @moduledoc """
  What a fox asks of its section (VMC-043i): a kit trusts who bred it or who
  used an egg on its parent, and glow berries come off the vines a fox picks.
  How foxes behave is the vanilla stages' (`animals`, `tame`).
  """
  use ExUnit.Case, async: false
  alias Valimc.Data.Blocks
  alias Valimc.Entity.{Body, Store}
  alias Valimc.Protocol.ItemStack
  alias Valimc.{TestBodies, TestScope, TestWait}
  alias Valimc.World.{Clock, Region}

  setup do
    nonce = System.unique_integer([:positive])
    key = {69_000 + rem(nonce, 333) * 3, 2951}
    base = Path.join(System.tmp_dir!(), "valimc-foxes-#{nonce}")
    day = Clock.snapshot().clocks["minecraft:overworld"].total_ticks
    # By day a fox looks for shade.
    :ok = Clock.configure({"minecraft:overworld", :ticks, 14_000})

    TestScope.isolate(TestScope.neighborhood(key),
      world_path: base,
      item_simulation: true,
      region_ticks: :manual
    )

    File.mkdir_p!(base)
    Valimc.TestDisk.write(base, key, :items, %{records: []})
    {rx, rz} = key
    {x0, z0} = {rx * 128 + 64, rz * 128 + 64}
    grass = Blocks.default_state("grass_block")

    floor =
      for x <- (x0 - 16)..(x0 + 16), z <- (z0 - 16)..(z0 + 16), into: %{} do
        {{x, 63, z}, grass}
      end

    Valimc.TestDisk.write(base, key, :blocks, floor)
    {:ok, owner} = Valimc.TestWorld.item_owner(key)

    on_exit(fn ->
      :ok = Clock.configure({"minecraft:overworld", :ticks, day})

      for k <- TestScope.neighborhood(key), {pid, _} <- Valimc.TestWorld.registered(k) do
        try do
          :sys.resume(pid)
          TestScope.kill(pid)
        catch
          :exit, _ -> :ok
        end
      end

      File.rm_rf(base)
    end)

    %{key: key, owner: owner, at: {x0, z0}}
  end

  defp fox(ctx, n, dx) do
    {x0, z0} = ctx.at
    {:ok, body} = Body.new("minecraft:fox")
    record = Store.body_record(body, <<n::128>>, {x0 + dx + 0.5, 64.0, z0 + 0.5})
    :ok = Region.drop_items(ctx.owner, [record])
  end

  defp step(ctx, ticks) do
    {pid, _} = ctx.owner
    TestScope.simulate(pid, ctx.key)
    for _ <- 1..ticks, do: Region.step({pid, nil}, 1)
  end

  defp trusted_by_kits(ctx) do
    for {_, %{kind: :mob} = e} <- Valimc.TestRegion.section(ctx.owner).entities.store.entries,
        %{type: "minecraft:fox", data: %{age: age, trusted: trusted}} <- [TestBodies.body(e)],
        age < 0,
        do: trusted
  end

  test "a kit trusts who bred it, or who made it from an egg", ctx do
    fox(ctx, 1, 0)
    fox(ctx, 2, 1)
    {x0, z0} = ctx.at
    holder = %{id: 70, x: x0 + 1.5, y: 64.0, z: z0 + 1.5, width: 0.6, height: 1.8}

    berries = %{
      item: ItemStack.new("sweet_berries"),
      infinite: false,
      player: <<9::128>>,
      sneaking: false,
      holder: holder
    }

    for n <- 1..2,
        do:
          assert(
            {:ok, %{hand: {:use, 1}}} = Region.interact_entity(ctx.owner, <<n::128>>, berries)
          )

    TestWait.until(fn ->
      step(ctx, 10)
      trusted_by_kits(ctx) != []
    end)

    assert trusted_by_kits(ctx) == [[<<9::128>>]]

    egg = %{item: ItemStack.new("fox_spawn_egg"), infinite: false, player: <<12::128>>}
    assert {:ok, %{hand: {:use, 1}}} = Region.interact_entity(ctx.owner, <<1::128>>, egg)
    assert Enum.sort(trusted_by_kits(ctx)) == [[<<9::128>>], [<<12::128>>]]
  end

  test "a fox picks the glow berries off cave vines", ctx do
    {x0, z0} = ctx.at
    # As high as it reaches.
    vines = {x0 + 2, 64, z0}
    Valimc.TestBlocks.set({x0 + 2, 65, z0}, Blocks.default_state("stone"))
    ripe = Blocks.state("cave_vines", %{"age" => "25", "berries" => "true"})
    Valimc.TestBlocks.set(vines, ripe)
    fox(ctx, 3, 0)

    TestWait.until(
      fn ->
        step(ctx, 20)
        {"berries", "false"} in Blocks.properties(Valimc.TestBlocks.get(vines))
      end,
      30_000
    )

    # They drop, and the fox takes them in its mouth.
    TestWait.until(fn ->
      step(ctx, 20)
      store = Valimc.TestRegion.section(ctx.owner).entities.store
      {:ok, {_, id, _}} = Store.find(store, <<3::128>>)
      held = TestBodies.body(store.entries[id]).mob.equipment[:mainhand]
      held == ItemStack.new("glow_berries")
    end)
  end
end
