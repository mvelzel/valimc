defmodule Valimc.SulfurCubeRegionTest do
  @moduledoc """
  Sulfur cubes in a region owner (VMC-043m6): fed, sheared, lit, bucketed,
  killed and hit by a player and by dispensers, also over the border of two
  sections, and over a restart. How they move and think is the `sulfur_cube`
  stage's.
  """
  use ExUnit.Case, async: false
  alias Valimc.Data.Blocks
  alias Valimc.Entity.{Body, Bucketable, Store}
  alias Valimc.Protocol.ItemStack
  alias Valimc.TestScope
  alias Valimc.World.{Containers, GameRules, Region}

  @cube <<49::128>>
  @player <<1::64, 7::64>>
  @type_name "minecraft:sulfur_cube"

  setup do
    nonce = System.unique_integer([:positive])
    a = {83_000 + rem(nonce, 111) * 9, 3121}
    b = {elem(a, 0) + 1, elem(a, 1)}
    base = Path.join(System.tmp_dir!(), "valimc-sulfur-cube-#{nonce}")

    TestScope.isolate([a, b],
      world_path: base,
      regionizer: false,
      item_simulation: true,
      region_ticks: :manual,
      random_tick_speed: 0
    )

    File.mkdir_p!(base)
    {edge, z} = {elem(b, 0) * 128, elem(a, 1) * 128 + 64}

    for {key, xs} <- [{a, (edge - 12)..(edge - 1)}, {b, edge..(edge + 12)}] do
      Valimc.TestDisk.write(base, key, :items, %{records: []})
      stone = Blocks.default_state("stone")

      Valimc.TestDisk.write(
        base,
        key,
        :blocks,
        for(x <- xs, z <- (z - 12)..(z + 12), into: %{}, do: {{x, 63, z}, stone})
      )
    end

    on_exit(fn ->
      GameRules.set(:tnt_explodes, true)

      for key <- [a, b], {pid, _} <- Valimc.TestWorld.registered(key), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    start(%{keys: {a, b}, edge: edge, z: z})
  end

  # Both sections in one group, on one process.
  defp start(%{keys: {a, b}} = ctx) do
    {:ok, {pa, ea}} = Valimc.TestWorld.item_owner(a)
    {:ok, {pb, eb}} = Valimc.TestWorld.item_owner(b)
    {:ok, [_]} = Region.hand_over(pb, pa)
    Valimc.TestWait.until(fn -> match?({^pa, _, _}, Valimc.TestWorld.lookup(b)) end)
    for {key, epoch} <- [{a, ea}, {b, eb}], do: :ok = TestScope.simulate({pa, epoch}, key)
    ctx = Map.merge(ctx, %{a: {pa, ea}, b: {pa, eb}})
    step(ctx, 1)
    ctx
  end

  defp step(%{a: {pid, _}}, ticks), do: {:ok, _} = Region.step({pid, nil}, ticks)

  defp until(ctx, limit, fun) do
    cond do
      fun.() ->
        :ok

      limit == 0 ->
        flunk("not in time")

      true ->
        step(ctx, 1)
        until(ctx, limit - 1, fun)
    end
  end

  defp set(owner, edits) do
    {:ok, observed} = Region.observe_blocks(owner, Map.keys(edits))
    {:ok, _} = Region.set_blocks(owner, observed.fence, edits)
  end

  # A big cube, holding `block`, `dx` from the border.
  defp cube(ctx, owner, dx, block \\ nil, data \\ %{}) do
    {:ok, body} = Body.spawned(@type_name, :command)
    body = %{body | data: Map.merge(body.data, Map.merge(%{size: 2, age: 0}, data))}

    held =
      if block,
        do: Valimc.Entity.EntityTag.held(@type_name, ItemStack.new(block)),
        else: %{no_ai: true}

    body = %{body | mob: Map.merge(body.mob, held)}

    :ok =
      Region.drop_items(owner, [
        Store.body_record(body, @cube, {ctx.edge + dx, 64.0, ctx.z + 0.5})
      ])

    step(ctx, 1)
  end

  defp entries(owner),
    do: Map.values(Valimc.TestRegion.section(owner).entities.store.entries)

  defp cubes(owner),
    do: for(%{body: %{type: @type_name}} = e <- entries(owner), do: Valimc.TestBodies.entry(e))

  defp find(ctx) do
    Enum.find(cubes(ctx.a) ++ cubes(ctx.b), &(&1.entity.uuid == @cube))
  end

  defp held(ctx) do
    case find(ctx).body.mob.equipment[:body] do
      %{item_id: id, count: 1} -> id
      nil -> nil
    end
  end

  defp lying(ctx, name) do
    id = ItemStack.new(name).item_id

    for owner <- [ctx.a, ctx.b],
        %{kind: :item, stack: %{item_id: ^id, count: n}} <- entries(owner),
        reduce: 0,
        do: (sum -> sum + n)
  end

  defp use_on(ctx, owner, name) do
    holder = %{id: 7, x: ctx.edge + 2.5, y: 64.0, z: ctx.z + 0.5, width: 0.6, height: 1.8}
    item = name && ItemStack.new(name)
    request = %{item: item, infinite: false, player: @player, holder: holder, hand: :main}
    Region.interact_entity(owner, @cube, request)
  end

  # A dispenser on the near side of the border, facing over it.
  defp dispenser(ctx, stack) do
    at = {ctx.edge - 1, 64, ctx.z}
    state = Blocks.state("dispenser", %{"facing" => "east", "triggered" => "false"})
    set(ctx.a, %{at => state})
    fill(ctx, at, stack)
    at
  end

  defp fill(ctx, at, stack) do
    Valimc.TestRegion.replace_section(ctx.a, fn section ->
      {:ok, held} = Containers.observe(section.containers, at)
      slots = put_elem(held.slots, 0, stack)
      {:ok, next, _} = Containers.replace(section.containers, at, held.revision, slots)
      %{section | containers: next}
    end)
  end

  defp slot(ctx, at) do
    {:ok, held} = Containers.observe(Valimc.TestRegion.section(ctx.a).containers, at)
    elem(held.slots, 0)
  end

  defp power(ctx, {x, y, z}) do
    above = {x, y + 1, z}
    set(ctx.a, %{above => Blocks.default_state("redstone_block")})
    step(ctx, 5)
    set(ctx.a, %{above => 0})
    step(ctx, 5)
  end

  defp id(name), do: ItemStack.new(name).item_id

  test "it takes one block by hand, gives it to shears, keeps it over a restart", ctx do
    cube(ctx, ctx.b, 3.5)
    assert use_on(ctx, ctx.b, "stick") == :pass
    assert {:ok, %{hand: {:use, 1}}} = use_on(ctx, ctx.b, "oak_planks")
    step(ctx, 1)
    assert held(ctx) == id("oak_planks")

    {pid, _} = ctx.a
    :ok = Region.flush(pid)
    TestScope.kill(pid)
    ctx = start(ctx)
    assert held(ctx) == id("oak_planks")
    assert %{body: %{data: %{size: 2}}} = find(ctx)

    assert {:ok, %{hand: {:wear, 1}}} = use_on(ctx, ctx.b, "shears")
    step(ctx, 1)
    assert held(ctx) == nil
    assert lying(ctx, "oak_planks") == 1
    # It does not take it right back.
    step(ctx, 60)
    assert lying(ctx, "oak_planks") == 1
  end

  test "flint and steel lights TNT in it, which goes off; not where TNT does not", ctx do
    cube(ctx, ctx.b, 3.5, "tnt")
    :ok = GameRules.set(:tnt_explodes, false)
    step(ctx, 1)
    assert use_on(ctx, ctx.b, "flint_and_steel") == :refused

    :ok = GameRules.set(:tnt_explodes, true)
    step(ctx, 1)
    assert {:ok, %{hand: {:wear, 1}}} = use_on(ctx, ctx.b, "flint_and_steel")
    step(ctx, 1)
    assert %{body: %{data: %{fuse: fuse, max_fuse: 120}}} = find(ctx)
    assert fuse in 118..120
    # Lit, it goes into no bucket.
    refute match?({:ok, _}, use_on(ctx, ctx.b, "bucket"))
    step(ctx, 115)
    assert find(ctx) != nil
    step(ctx, 8)
    assert cubes(ctx.b) == []

    # Its crater comes a job later.
    cell = {ctx.edge + 3, 63, ctx.z}

    Valimc.TestWait.until(fn ->
      step(ctx, 1)
      match?({:ok, %{blocks: %{^cell => 0}}}, Region.observe_blocks(ctx.b, [cell]))
    end)
  end

  test "a dispenser over the border feeds, shears and lights it", ctx do
    cube(ctx, ctx.b, 0.6)
    at = dispenser(ctx, ItemStack.new("oak_planks", 2))
    power(ctx, at)
    assert held(ctx) == id("oak_planks")
    assert slot(ctx, at).count == 1
    # Another block drops: it takes no second one.
    fill(ctx, at, ItemStack.new("shears"))
    power(ctx, at)
    assert held(ctx) == nil
    assert lying(ctx, "oak_planks") == 1
    assert slot(ctx, at).components == %{"minecraft:damage" => 1}

    fill(ctx, at, ItemStack.new("tnt"))
    power(ctx, at)
    assert held(ctx) == id("tnt")
    assert slot(ctx, at) == nil
    fill(ctx, at, ItemStack.new("flint_and_steel"))
    power(ctx, at)
    assert find(ctx).body.data.fuse in 100..120
  end

  test "a bucket holds it with its block, and a dispenser lets it out over the border", ctx do
    cube(ctx, ctx.b, 3.5, "magma_block")
    assert {:ok, %{hand: {:capture, bucket}}} = use_on(ctx, ctx.b, "bucket")
    step(ctx, 1)
    assert find(ctx) == nil
    assert Valimc.Blocks.Fluids.bucket(bucket.item_id) == {:mob, nil}

    at = dispenser(ctx, bucket)
    power(ctx, at)
    assert slot(ctx, at).item_id == id("bucket")
    assert [%{body: %{data: data, mob: mob}, entity: %{x: x}}] = cubes(ctx.b)
    assert %{size: 2, from_bucket: true} = data
    assert mob.equipment[:body].item_id == id("magma_block")
    assert_in_delta x, ctx.edge + 0.5, 0.3
  end

  test "killed, a big one leaves two small ones and its block", ctx do
    cube(ctx, ctx.b, 3.5, "oak_planks")
    Region.kill_entities(ctx.b, [@cube])
    until(ctx, 30, fn -> find(ctx) == nil end)
    assert [%{size: 1, age: a}, %{size: 1, age: b}] = Enum.map(cubes(ctx.b), & &1.body.data)
    assert a < 0 and b < 0
    assert lying(ctx, "oak_planks") == 1
  end

  test "a player's hit throws a ball over the border and hurts it not", ctx do
    cube(ctx, ctx.b, 1.0, "oak_planks")
    step(ctx, 5)
    health = find(ctx).body.mob.living.health.value
    {x, z} = {ctx.edge + 3.0, ctx.z + 0.5}

    hit = %{
      source: Valimc.Living.DamageSource.new(:player_attack),
      amount: 6.0,
      position: {x, 64.0, z},
      attacker: %{
        uuid: @player,
        entity_id: 7,
        player: true,
        name: "Tester",
        creative: false,
        type: "minecraft:player",
        mainhand: nil,
        luck: 0.0,
        aim: {{x, 65.62, z}, {90.0, 40.0}, {x, 64.0, z}}
      },
      knockback: 0.0
    }

    assert {:ok, _} = Region.hurt_entity(ctx.b, @cube, hit)
    until(ctx, 60, fn -> Enum.any?(cubes(ctx.a), &(&1.entity.uuid == @cube)) end)
    assert find(ctx).body.mob.living.health.value == health
    assert cubes(ctx.b) == []
  end
end
