defmodule Valimc.WitherRegionTest do
  @moduledoc """
  A wither in a region owner (VMC-045b2a), at the border of two sections:
  its charge and blast, the blocks it breaks, its skulls, what it leaves and
  what a restart keeps; how it is built and its roses (VMC-045b2b). How it flies and shoots is the `wither` stage's.
  """
  use ExUnit.Case, async: false
  alias Valimc.Blocks.BlockEntityTypes
  alias Valimc.Data.{Blocks, EffectTypes, NBT}
  alias Valimc.Entity.{Body, Projectile, Store}
  alias Valimc.Living.DamageSource
  alias Valimc.Protocol.ItemStack
  alias Valimc.TestScope
  alias Valimc.World.{BlockEntities, Clock, Containers, GameRules, Region}

  @wither <<61::128>>
  @cow <<62::128>>
  @withered EffectTypes.id("wither")

  setup do
    nonce = System.unique_integer([:positive])
    key = {81_000 + rem(nonce, 111) * 9, 3141}
    {rx, rz} = key
    east = {rx + 1, rz}
    base = Path.join(System.tmp_dir!(), "valimc-wither-#{nonce}")

    TestScope.isolate([key, east],
      world_path: base,
      item_simulation: true,
      region_ticks: :manual,
      regionizer: false,
      random_tick_speed: 0
    )

    {%{level: level}, _} = Clock.difficulty()
    :ok = Clock.configure({:difficulty, 2, true})
    on_exit(fn -> Clock.configure({:difficulty, level, true}) end)

    File.mkdir_p!(base)
    {x0, z0} = {(rx + 1) * 128, rz * 128 + 64}

    for {side, xs} <- [{key, (x0 - 16)..(x0 - 1)}, {east, x0..(x0 + 15)}] do
      floor =
        for x <- xs, z <- (z0 - 16)..(z0 + 16), into: %{} do
          {{x, 63, z}, b("bedrock")}
        end

      Valimc.TestDisk.write(base, side, :items, %{records: []})
      Valimc.TestDisk.write(base, side, :blocks, floor)
    end

    on_exit(fn ->
      for k <- [key, east], {pid, _} <- Valimc.TestWorld.registered(k), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    ctx = join(%{key: key, next: east, x: x0, z: z0})
    step(ctx, 1)
    ctx
  end

  # Both sections in one owner.
  defp join(ctx) do
    {:ok, {pid, _} = owner} = Valimc.TestWorld.item_owner(ctx.key)
    {:ok, {other, epoch}} = Valimc.TestWorld.item_owner(ctx.next)
    {:ok, [_]} = Region.hand_over(other, pid)
    Valimc.TestWait.until(fn -> match?({^pid, _, _}, Valimc.TestWorld.lookup(ctx.next)) end)
    :ok = TestScope.simulate({pid, epoch}, ctx.next)
    Map.merge(ctx, %{owner: owner, beyond: {pid, epoch}})
  end

  defp restart(ctx) do
    :ok = Region.flush(elem(ctx.owner, 0))
    TestScope.kill(elem(ctx.owner, 0))
    join(ctx)
  end

  defp b(name, properties \\ %{}), do: Blocks.state(name, properties)

  defp step(ctx, ticks) do
    {pid, _} = ctx.owner
    TestScope.simulate(pid, ctx.key)
    {:ok, _} = Region.step({pid, nil}, ticks)
  end

  defp put(ctx, type, uuid, {dx, y, dz}, change \\ & &1) do
    {:ok, body} = Body.spawned("minecraft:" <> type, :command)
    owner = if dx < 0, do: ctx.owner, else: ctx.beyond
    at = {ctx.x + dx, y, ctx.z + dz}
    :ok = Region.drop_items(owner, [Store.body_record(change.(body), uuid, at)])
    step(ctx, 1)
  end

  defp still(body), do: put_in(body.mob.no_ai, true)

  defp set(ctx, edits) do
    edits = Map.new(edits, fn {{dx, y, dz}, state} -> {{ctx.x + dx, y, ctx.z + dz}, state} end)

    for {west?, some} <- Enum.group_by(edits, fn {{x, _, _}, _} -> x < ctx.x end),
        some <- Enum.chunk_every(some, 32) do
      owner = if west?, do: ctx.owner, else: ctx.beyond
      some = Map.new(some)
      {:ok, observed} = Region.observe_blocks(owner, Map.keys(some))
      {:ok, _} = Region.set_blocks(owner, observed.fence, some)
    end
  end

  defp hold(ctx, cell, stack) do
    Valimc.TestRegion.replace_section(ctx.owner, fn section ->
      containers = section.containers

      {:ok, containers, entry} =
        case containers.entries[cell] do
          nil -> Containers.create(containers, ctx.key, cell, 3)
          entry -> {:ok, containers, entry}
        end

      slots = put_elem(entry.slots, 0, stack)
      {:ok, containers, _} = Containers.replace(containers, cell, entry.revision, slots)
      %{section | containers: containers}
    end)
  end

  # A bee that has long been in the hive at `cell`.
  defp house(ctx, cell) do
    bee = %{
      "entity_data" => {:compound, %{"id" => {:string, "minecraft:bee"}}},
      "ticks_in_hive" => {:int, 0},
      "min_ticks_in_hive" => {:int, 6000}
    }

    Valimc.TestRegion.replace_section(ctx.owner, fn section ->
      tag = {:compound, %{"bees" => NBT.list([{:compound, bee}])}}
      type = BlockEntityTypes.type_id(b("beehive"))
      {:ok, entities} = BlockEntities.write(section.block_entities, cell, type, tag)
      %{section | block_entities: entities}
    end)
  end

  defp get(ctx, {dx, y, dz}) do
    at = {ctx.x + dx, y, ctx.z + dz}
    owner = if dx < 0, do: ctx.owner, else: ctx.beyond
    {:ok, %{blocks: %{^at => state}}} = Region.observe_blocks(owner, [at])
    Blocks.name(Blocks.block_id(state))
  end

  defp entries(ctx) do
    for owner <- [ctx.owner, ctx.beyond],
        {_, entry} <- Valimc.TestRegion.section(owner).entities.store.entries,
        do: entry
  end

  defp entry(ctx, uuid), do: Enum.find(entries(ctx), &(&1.entity.uuid == uuid))
  defp living(ctx, uuid), do: Store.record(entry(ctx, uuid)).mob.living
  defp health(ctx, uuid), do: living(ctx, uuid).health.value

  defp items(ctx),
    do: for(%{kind: :item, stack: stack} = e <- entries(ctx), do: {stack, e.motion})

  defp hurt(ctx, uuid, hit) do
    owner = if entry(ctx, uuid).entity.x < ctx.x, do: ctx.owner, else: ctx.beyond
    hit = Map.merge(%{source: DamageSource.new(:mob_attack), attacker: nil}, hit)
    Region.hurt_entity(owner, uuid, hit)
  end

  defp skull(ctx, {dx, y, dz}, velocity, dangerous) do
    %{entity: e} = entry(ctx, @wither)
    owner = %{uuid: e.uuid, id: e.entity_id, player: false, type: "minecraft:wither"}
    body = Projectile.new("minecraft:wither_skull", owner)
    body = %{body | velocity: velocity, data: %{body.data | dangerous: dangerous}}
    side = if dx < 0, do: ctx.owner, else: ctx.beyond
    at = {ctx.x + dx, y, ctx.z + dz}
    uuid = :crypto.strong_rand_bytes(16)
    :ok = Region.drop_items(side, [Store.body_record(body, uuid, at)])
    uuid
  end

  test "its charge ends in a blast that spares it, on both sides of the border", ctx do
    set(ctx, for(dx <- -4..3, dz <- -4..4, abs(dz) == 4, do: {{dx, 64, dz}, b("stone")}))
    put(ctx, "cow", @cow, {4.5, 64.0, 0.5}, &still/1)

    put(ctx, "wither", @wither, {0.5, 64.0, 0.5}, fn body ->
      %{body | data: %{body.data | invul: 40}}
    end)

    # While it charges nothing hurts it.
    {:ok, %{hurt: false}} = hurt(ctx, @wither, %{amount: 50.0})
    step(ctx, 20)
    # It outlives a restart where it was.
    assert entry(ctx, @wither).body.data.invul in 15..25
    ctx = restart(ctx)
    assert entry(ctx, @wither).body.data.invul in 15..25
    step(ctx, 30)
    assert entry(ctx, @wither).body.data.invul == 0
    before = health(ctx, @wither)
    step(ctx, 1)
    assert health(ctx, @wither) >= before
    assert entry(ctx, @cow) == nil or not entry(ctx, @cow).body.alive

    Valimc.TestWait.until(fn ->
      step(ctx, 1)
      get(ctx, {-2, 64, 4}) == "air" and get(ctx, {2, 64, 4}) == "air"
    end)
  end

  test "struck, it breaks what is around it with all it held", ctx do
    # Held in a shaft of stone.
    set(ctx, for(dx <- -2..2, y <- 64..68, dz <- -2..2, do: {{dx, y, dz}, b("stone")}))
    set(ctx, for(y <- 64..67, do: {{0, y, 0}, b("air")}))

    set(ctx, %{
      {-1, 65, 1} => b("chest"),
      {-1, 66, -1} => b("beehive"),
      {1, 65, 1} => b("obsidian"),
      {1, 66, 1} => b("bedrock")
    })

    hold(ctx, {ctx.x - 1, 65, ctx.z + 1}, ItemStack.new("diamond", 3))
    house(ctx, {ctx.x - 1, 66, ctx.z - 1})

    put(ctx, "wither", @wither, {0.5, 64.0, 0.5})
    {:ok, %{hurt: true}} = hurt(ctx, @wither, %{amount: 5.0})
    step(ctx, 25)
    assert get(ctx, {-1, 65, 1}) == "air"
    assert get(ctx, {1, 65, 1}) == "air"
    assert get(ctx, {1, 66, 1}) == "bedrock"

    dropped = for {stack, _} <- items(ctx), do: %{stack | count: 1}

    for name <- ~w(diamond chest obsidian cobblestone),
        do: assert(ItemStack.new(name) in dropped)

    # The hive's bee is out.
    assert Enum.any?(entries(ctx), &match?(%{body: %{type: "minecraft:bee"}}, &1))
  end

  test "a skull withers what it hits, and what it kills heals it", ctx do
    put(ctx, "cow", @cow, {-6.5, 64.0, 0.5}, &still/1)
    put(ctx, "wither", @wither, {10.5, 64.0, 0.5}, &still/1)
    {:ok, _} = hurt(ctx, @wither, %{amount: 100.0})
    before = health(ctx, @wither)

    skull(ctx, {-4.5, 64.5, 0.5}, {-0.5, 0.0, 0.0}, false)
    step(ctx, 10)

    assert %{health: %{value: left}, effects: %{@withered => [{ticks, 1, _, _, _} | _]}} =
             living(ctx, @cow)

    assert left < 10.0 and ticks in 185..200

    skull(ctx, {-4.5, 64.5, 0.5}, {-0.5, 0.0, 0.0}, false)
    step(ctx, 10)
    assert entry(ctx, @cow) == nil or not entry(ctx, @cow).body.alive
    assert_in_delta health(ctx, @wither), before + 5.0, 1.0
  end

  test "a blue skull goes through obsidian and keeps its colour over a restart", ctx do
    put(ctx, "wither", @wither, {10.5, 64.0, 0.5}, &still/1)
    wall = for y <- 64..66, dz <- -1..1, do: {{-6, y, dz}, b("obsidian")}
    set(ctx, wall)
    skull(ctx, {-4.5, 65.5, 0.5}, {-0.5, 0.0, 0.0}, false)
    step(ctx, 15)
    assert get(ctx, {-6, 65, 0}) == "obsidian"

    blue = skull(ctx, {-3.5, 65.5, 0.5}, {-0.1, 0.0, 0.0}, true)
    step(ctx, 1)
    ctx = restart(ctx)
    assert %{dangerous: true} = entry(ctx, blue).body.data

    Valimc.TestWait.until(fn ->
      step(ctx, 1)
      get(ctx, {-6, 65, 0}) == "air"
    end)
  end

  test "below half its health it turns arrows away, and no other wither hurts it", ctx do
    put(ctx, "wither", @wither, {0.5, 64.0, 0.5}, &still/1)
    e = entry(ctx, @wither).entity
    arrow = %{uuid: <<1::128>>, entity_id: 1, player: false, type: "minecraft:arrow"}
    pillager = %{uuid: <<2::128>>, entity_id: 2, player: false, type: "minecraft:pillager"}
    shot = %{source: DamageSource.new(:arrow), amount: 6.0, attacker: pillager, direct: arrow}

    assert {:ok, %{hurt: true}} = hurt(ctx, @wither, shot)
    step(ctx, 25)
    assert {:ok, %{hurt: true}} = hurt(ctx, @wither, %{amount: 200.0})
    step(ctx, 25)
    assert health(ctx, @wither) < 150.0
    assert {:ok, %{hurt: false}} = hurt(ctx, @wither, shot)

    assert {:ok, %{hurt: false}} =
             hurt(ctx, @wither, %{source: DamageSource.new(:drown), amount: 6.0})

    other = %{uuid: <<3::128>>, entity_id: 3, player: false, type: "minecraft:wither"}
    skull = %{source: DamageSource.new(:wither_skull), amount: 8.0, attacker: other}
    assert {:ok, %{hurt: false}} = hurt(ctx, @wither, skull)
    assert e.entity_id == entry(ctx, @wither).entity.entity_id
  end

  defp slot(ctx, cell) do
    {:ok, entry} =
      Containers.observe(Valimc.TestRegion.section(ctx.owner).containers, cell)

    elem(entry.slots, 0)
  end

  # The dispenser at `{dx, y, dz}` fires.
  defp fire(ctx, {dx, y, dz}) do
    set(ctx, [{{dx, y + 1, dz}, b("redstone_block")}])
    step(ctx, 6)
    set(ctx, [{{dx, y + 1, dz}, b("air")}])
    step(ctx, 6)
  end

  # VMC-045b2b.
  test "a dispenser's skull completes one across the border, but not in peace", ctx do
    skull = ItemStack.new("wither_skeleton_skull")
    set(ctx, for(dx <- -1..1, do: {{dx, 65, 0}, b("soul_soil")}))
    set(ctx, [{{0, 64, 0}, b("soul_sand")}, {{0, 66, 0}, b("wither_skeleton_skull")}])
    set(ctx, [{{-2, 66, 0}, b("dispenser", %{"facing" => "east", "triggered" => "false"})}])
    cell = {ctx.x - 2, 66, ctx.z}
    withers = fn -> for %{body: %{type: "minecraft:wither"}} = e <- entries(ctx), do: e end

    # It sets one wherever a wither could come of it.
    hold(ctx, cell, skull)
    fire(ctx, {-2, 66, 0})
    assert get(ctx, {-1, 66, 0}) == "wither_skeleton_skull"
    assert slot(ctx, cell) == nil and withers.() == []

    set(ctx, [{{-1, 66, 0}, b("air")}, {{1, 66, 0}, b("wither_skeleton_wall_skull")}])
    :ok = Clock.configure({:difficulty, 0, true})
    hold(ctx, cell, skull)
    fire(ctx, {-2, 66, 0})
    assert get(ctx, {-1, 66, 0}) == "air"
    assert slot(ctx, cell) == skull and withers.() == []

    :ok = Clock.configure({:difficulty, 2, true})
    fire(ctx, {-2, 66, 0})
    assert slot(ctx, cell) == nil
    assert [%{entity: e, body: body}] = withers.()
    assert {e.x, e.z} == {ctx.x + 0.5, ctx.z + 0.5}
    assert_in_delta e.y, 64.55, 0.56
    assert body.data.invul in 200..219
    assert Store.record(entry(ctx, e.uuid)).mob.living.health.value < 150.0

    for {dx, y} <- [{-1, 66}, {0, 66}, {1, 66}, {-1, 65}, {0, 65}, {1, 65}, {0, 64}],
        do: assert(get(ctx, {dx, y, 0}) == "air")
  end

  test "what it kills leaves a wither rose, in soil or as an item", ctx do
    on_exit(fn -> GameRules.set(:mob_griefing, true) end)
    rose = ItemStack.new("wither_rose")
    set(ctx, [{{-7, 63, 0}, b("grass_block")}])
    put(ctx, "wither", @wither, {10.5, 64.0, 0.5}, &still/1)
    %{entity: e} = entry(ctx, @wither)
    foe = %{uuid: e.uuid, entity_id: e.entity_id, player: false, type: "minecraft:wither"}

    kill = fn dx ->
      put(ctx, "cow", @cow, {dx, 64.0, 0.5}, &still/1)
      {:ok, %{hurt: true}} = hurt(ctx, @cow, %{amount: 50.0, attacker: foe})
      step(ctx, 25)
      for({^rose, _} <- items(ctx), do: rose) |> length()
    end

    # Bedrock grows none.
    assert kill.(-3.5) == 1
    assert get(ctx, {-4, 64, 0}) == "air"
    assert kill.(-6.5) == 1
    assert get(ctx, {-7, 64, 0}) == "wither_rose"
    # Nor does one grow where a rose stands.
    assert kill.(-6.5) == 2

    set(ctx, [{{-7, 64, 0}, b("air")}])
    GameRules.set(:mob_griefing, false)
    assert kill.(-6.5) == 3
    assert get(ctx, {-7, 64, 0}) == "air"
  end

  test "a skull's blast takes the rose of what it killed", ctx do
    set(ctx, for(dz <- -1..1, dx <- -8..-6, do: {{dx, 63, dz}, b("grass_block")}))
    put(ctx, "wither", @wither, {10.5, 64.0, 0.5}, &still/1)

    put(ctx, "cow", @cow, {-6.5, 64.0, 0.5}, fn body ->
      put_in(still(body).mob.living.health.value, 1.0)
    end)

    skull(ctx, {-4.5, 64.5, 0.5}, {-0.5, 0.0, 0.0}, false)
    step(ctx, 25)
    assert entry(ctx, @cow) == nil or not entry(ctx, @cow).body.alive
    rose = ItemStack.new("wither_rose")

    Valimc.TestWait.until(fn ->
      step(ctx, 1)
      Enum.any?(items(ctx), &match?({^rose, _}, &1))
    end)

    assert get(ctx, {-7, 64, 0}) == "air"
  end

  test "it leaves a star that lasts twice as long, and fifty points", ctx do
    put(ctx, "wither", @wither, {-3.5, 64.0, 0.5}, &still/1)
    {:ok, _} = hurt(ctx, @wither, %{amount: 1000.0})
    step(ctx, 1)
    star = ItemStack.new("nether_star")
    assert [{^star, %{age: age}}] = items(ctx)
    assert age in -6000..-5990
  end
end
