defmodule Valimc.WildRegionTest do
  @moduledoc """
  Blocks that follow their random ticks and neighbours, in a region owner
  (VMC-031d): what the rules hand the owner (falling stalactites and
  suspicious sand, dripleaves under a mob), statues that keep their data as
  they age, dried ghasts and the piglins of nether portals. What the rules
  themselves do is `check_fluids.exs`' (the `wild` stage).
  """
  use ExUnit.Case, async: true
  alias Valimc.Blocks.{DriedGhast, NetherPortal}
  alias Valimc.Data.Blocks
  alias Valimc.Entity.{Body, Store}
  alias Valimc.TestScope
  alias Valimc.World.Region

  setup context do
    nonce = System.unique_integer([:positive])
    key = {74_000 + rem(nonce, 111) * 9, 3103}
    base = Path.join(System.tmp_dir!(), "valimc-wild-#{nonce}")

    TestScope.isolate([key],
      world_path: base,
      item_simulation: true,
      region_ticks: :manual,
      random_tick_speed: Map.get(context, :speed, 0)
    )

    File.mkdir_p!(base)
    Valimc.TestDisk.write(base, key, :items, %{records: []})
    {rx, rz} = key
    {x0, z0} = {rx * 128 + 64, rz * 128 + 64}

    floor =
      for x <- (x0 - 8)..(x0 + 8),
          z <- (z0 - 8)..(z0 + 8),
          into: %{},
          do: {{x, 63, z}, b("stone")}

    Valimc.TestDisk.write(base, key, :blocks, floor)
    {:ok, owner} = Valimc.TestWorld.item_owner(key)

    on_exit(fn ->
      for {pid, _} <- Valimc.TestWorld.registered(key), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    %{key: key, owner: owner, at: {x0, z0}}
  end

  defp b(name, properties \\ %{}), do: Blocks.state(name, properties)

  defp step(ctx, ticks) do
    {pid, _} = ctx.owner
    TestScope.simulate(pid, ctx.key)
    {:ok, _} = Region.step({pid, nil}, ticks)
  end

  defp set(ctx, edits) do
    {:ok, observed} = Region.observe_blocks(ctx.owner, Map.keys(edits))
    {:ok, _} = Region.set_blocks(ctx.owner, observed.fence, edits)
  end

  defp get(ctx, position) do
    {:ok, %{blocks: %{^position => state}}} = Region.observe_blocks(ctx.owner, [position])
    state
  end

  defp entries(ctx), do: Map.values(Valimc.TestRegion.section(ctx.owner).entities.store.entries)

  defp bodies(ctx) do
    for %{kind: kind} = entry <- entries(ctx),
        kind in [:mob, :object],
        body = Valimc.TestBodies.body(entry),
        match?(%Body{}, body),
        do: {entry.entity, body}
  end

  defp mob(type, {x, y, z}) do
    {:ok, body} = Body.new("minecraft:" <> type)
    body = %{body | mob: %{body.mob | no_ai: true}}
    Store.body_record(body, :crypto.strong_rand_bytes(16), {x, y, z})
  end

  test "a packet under way goes out though leaves count their distance anew", ctx do
    {x, z} = ctx.at
    {pid, _} = ctx.owner
    chunk = {div(x, 16), div(z, 16)}
    leaf = &b("oak_leaves", %{"distance" => &1})
    TestScope.simulate(pid, ctx.key)

    # The request and the ticks are in the owner's mailbox before the packet is done.
    asked_then = fn edits ->
      set(ctx, edits)
      request = Valimc.World.request_chunk(pid, chunk)
      step(ctx, 3)
      {:reply, frame} = :gen_server.receive_response(request, 60_000)
      {frame, GenServer.call(pid, {:chunk, chunk})}
    end

    {first, second} = asked_then.(%{{x, 67, z} => b("oak_log"), {x + 1, 67, z} => leaf.("3")})
    assert get(ctx, {x + 1, 67, z}) == leaf.("1")
    assert first != second
    # What went out was not kept: the next packet holds the leaf as it is.
    assert second == GenServer.call(pid, {:chunk, chunk})
  end

  @tag speed: 512
  test "a felled tree's leaves go, one beside a log stays", ctx do
    {x, z} = ctx.at
    leaves = b("oak_leaves", %{"distance" => "1"})

    crown =
      for dx <- -2..2, dz <- -2..2, y <- 67..68, into: %{}, do: {{x + dx, y, z + dz}, leaves}

    set(ctx, Map.put(crown, {x, 67, z}, b("oak_log")))
    step(ctx, 60)

    assert Enum.all?(
             Map.keys(crown) -- [{x, 67, z}],
             &(Blocks.name(Blocks.block_id(get(ctx, &1))) == "oak_leaves")
           )

    set(ctx, %{{x, 67, z} => b("air"), {x + 5, 67, z} => b("oak_log")})
    set(ctx, %{{x + 6, 67, z} => leaves})
    step(ctx, 400)
    assert Enum.all?(Map.keys(crown), &(get(ctx, &1) == b("air")))
    assert get(ctx, {x + 6, 67, z}) == leaves
  end

  test "a stalactite cut off falls on what stands under it by its length", ctx do
    {x, z} = ctx.at
    stalactite = &b("pointed_dripstone", %{"vertical_direction" => "down", "thickness" => &1})
    :ok = Region.drop_items(ctx.owner, [mob("iron_golem", {x + 0.5, 64.0, z + 0.5})])

    set(ctx, %{
      {x, 80, z} => b("stone"),
      {x, 79, z} => stalactite.("frustum"),
      {x, 78, z} => stalactite.("tip")
    })

    [{_, before}] = bodies(ctx)
    set(ctx, %{{x, 80, z} => b("air")})
    step(ctx, 60)
    assert get(ctx, {x, 79, z}) == b("air")

    assert {_, golem} =
             List.keyfind(
               for({_, body} <- bodies(ctx), do: {body.type, body}),
               "minecraft:iron_golem",
               0
             )

    # A tip under one piece counts as six; it falls some eleven blocks: the most, 40.
    assert before.mob.living.health.value - golem.mob.living.health.value == 40.0
    # Neither piece can stay: both lie there as items.
    assert [stack | _] = for(%{kind: :item, stack: stack} <- entries(ctx), do: stack)
    assert stack.item_id == Valimc.Protocol.ItemStack.new("pointed_dripstone").item_id
  end

  test "suspicious sand breaks where it lands", ctx do
    {x, z} = ctx.at
    set(ctx, %{{x, 66, z} => b("stone"), {x, 67, z} => b("suspicious_sand")})
    set(ctx, %{{x, 66, z} => b("air")})
    step(ctx, 40)
    assert get(ctx, {x, 67, z}) == b("air")
    assert get(ctx, {x, 64, z}) == b("air")
    assert entries(ctx) == []
  end

  test "a mob tilts a big dripleaf, which lets it down and stands up again", ctx do
    {x, z} = ctx.at
    set(ctx, %{{x, 64, z} => b("clay"), {x, 65, z} => b("big_dripleaf")})
    :ok = Region.drop_items(ctx.owner, [mob("cow", {x + 0.5, 65.9375, z + 0.5})])
    step(ctx, 3)
    assert Map.new(Blocks.properties(get(ctx, {x, 65, z})))["tilt"] == "unstable"
    step(ctx, 25)
    assert Map.new(Blocks.properties(get(ctx, {x, 65, z})))["tilt"] == "full"
  end

  @tag speed: 4096
  test "a golem statue keeps its name as it ages", ctx do
    {x, z} = ctx.at
    at = {x, 64, z}
    statue = b("copper_golem_statue", %{"copper_golem_pose" => "sitting", "facing" => "east"})

    tag =
      {:compound, %{"components" => {:compound, %{"minecraft:custom_name" => {:string, "Rust"}}}}}

    set(ctx, %{at => statue})
    type = Valimc.Blocks.BlockEntityTypes.type_id(statue)
    {:ok, nbt} = Valimc.World.BlockEntities.encode_nbt(tag)
    {:ok, _} = Region.put_block_entities(ctx.owner, %{at => {type, nbt}})
    step(ctx, 200)
    aged = get(ctx, at)
    assert Blocks.name(Blocks.block_id(aged)) != "copper_golem_statue"
    assert Blocks.properties(aged) == Blocks.properties(statue)
    assert {:ok, %{nbt: ^nbt}} = Region.block_entity(ctx.owner, at)
  end

  describe "dried ghasts" do
    test "drink in water, dry out of it, and look at themselves 5000 ticks on" do
      at = {1, 64, 2}
      dry = b("dried_ghast")
      wet = &b("dried_ghast", %{"waterlogged" => "true", "hydration" => &1, "facing" => "west"})
      look = [{:schedule, at, dry, 5000, 0}]
      none = fn _ -> 0 end

      assert DriedGhast.random_tick(at, dry, nil, none) == []
      assert DriedGhast.random_tick(at, wet.("0"), nil, none) == look

      assert DriedGhast.random_tick(at, b("dried_ghast", %{"hydration" => "2"}), nil, none) ==
               look

      assert [{:sound, ^at, _, 1.0, 1.0}, {:set, ^at, next}] =
               DriedGhast.scheduled_tick(at, wet.("2"), nil, none)

      assert next == wet.("3")

      assert DriedGhast.scheduled_tick(at, b("dried_ghast", %{"hydration" => "2"}), nil, none) ==
               [{:set, at, b("dried_ghast", %{"hydration" => "1"})}]

      # Full, it is a ghastling that looks where it looked, in the water it lay in.
      assert DriedGhast.scheduled_tick(at, wet.("3"), nil, none) == [
               {:set, at, b("water")},
               {:mob, "minecraft:happy_ghast", {1.5, 64.0, 2.5},
                %{data: %{age: -24_000}, yaw: 90.0}},
               {:sound, at, "minecraft:entity.ghastling.spawn", 1.0, 1.0}
             ]
    end

    @tag speed: 64
    test "one in water has drunk after five thousand ticks", ctx do
      {x, z} = ctx.at
      set(ctx, %{{x, 64, z} => b("dried_ghast", %{"waterlogged" => "true"})})
      for _ <- 1..5, do: step(ctx, 1000)
      step(ctx, 700)
      assert Map.new(Blocks.properties(get(ctx, {x, 64, z})))["hydration"] == "1"
    end
  end

  test "a nether portal lets a zombified piglin out onto the floor under it" do
    portal = b("nether_portal")

    world = fn floor ->
      &Map.get(%{{0, 63, 0} => floor, {0, 64, 0} => portal, {0, 65, 0} => portal}, &1, 0)
    end

    context = %{piglin_chance: fn _ -> 2 end, spawns_near?: fn _ -> true end}
    tick = &NetherPortal.random_tick({0, 65, 0}, portal, world.(&1), fn 2000 -> &2 end, &3)

    assert [{:mob, "minecraft:zombified_piglin", {0.5, 64.0, 0.5}, opts}] =
             tick.(b("obsidian"), 1, context)

    assert %{finalize: :structure, portal_cooldown: 300} = opts
    # Fire does not hurt it, so magma holds it; leaves do not.
    assert [_] = tick.(b("magma_block"), 1, context)
    assert tick.(b("oak_leaves"), 1, context) == []
    assert tick.(b("obsidian"), 2, context) == []
    assert tick.(b("obsidian"), 0, %{context | spawns_near?: fn _ -> false end}) == []
  end
end
