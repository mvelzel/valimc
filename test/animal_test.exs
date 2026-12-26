defmodule Valimc.AnimalLeadRecordTest do
  @moduledoc "A farm animal's lead and home in its record (VMC-043c3)."
  use ExUnit.Case, async: true
  alias Valimc.Entity.{Body, Mob}

  test "a lead and home are saved; a restored lead looks for its holder" do
    {:ok, cow} = Body.new("minecraft:cow")
    leash = %{holder: {:player, <<9::128>>}, id: 70, momentum: 0.0, restored: false}
    mob = %{cow.mob | leash: leash, home: {{2, 64, 0}, 5}}
    {:ok, restored} = Mob.restore("minecraft:cow", Mob.record(mob))
    assert restored.leash == %{leash | id: nil, restored: true}
    assert restored.home == {{2, 64, 0}, 5}
  end
end

defmodule Valimc.AnimalRegionTest do
  @moduledoc "Farm animals in their owner (VMC-043c): breeding's calf and orb, shearing's wool, a mooshroom's cow."
  use ExUnit.Case, async: true
  alias Valimc.Entity.{Body, Store}
  alias Valimc.Protocol.ItemStack
  alias Valimc.TestScope
  alias Valimc.World.Region

  setup do
    nonce = System.unique_integer([:positive])
    key = {66_000 + rem(nonce, 333) * 3, 2400}
    base = Path.join(System.tmp_dir!(), "valimc-animals-#{nonce}")

    TestScope.isolate(TestScope.neighborhood(key),
      world_path: base,
      item_simulation: true,
      region_ticks: :manual
    )

    File.mkdir_p!(base)
    Valimc.TestDisk.write(base, key, :items, %{records: []})
    {:ok, owner} = Valimc.TestWorld.item_owner(key)
    {rx, rz} = key
    {x0, z0} = {rx * 128 + 8, rz * 128 + 8}
    grass = Valimc.Data.Blocks.default_state("grass_block")

    for x <- (x0 - 6)..(x0 + 6),
        z <- (z0 - 6)..(z0 + 6),
        do: Valimc.TestBlocks.set({x, 63, z}, grass)

    on_exit(fn ->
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

    %{key: key, owner: owner, at: {x0 + 0.5, z0 + 0.5}}
  end

  defp summon(ctx, type, uuid, {dx, dz}, data \\ %{}) do
    {x, z} = ctx.at
    {:ok, body} = Body.new(type)
    body = %{body | data: Map.merge(body.data, data)}
    :ok = Region.drop_items(ctx.owner, [Store.body_record(body, uuid, {x + dx, 64.0, z + dz})])
  end

  defp store(ctx), do: Valimc.TestRegion.section(ctx.owner).entities.store

  defp step(ctx, ticks) do
    {pid, _} = ctx.owner
    TestScope.simulate(pid, ctx.key)
    for _ <- 1..ticks, do: Region.step({pid, nil}, 1)
  end

  test "two cows in love breed: a calf where one stood and an orb", ctx do
    summon(ctx, "minecraft:cow", <<1::128>>, {0.0, 0.0}, %{in_love: 600})
    summon(ctx, "minecraft:cow", <<2::128>>, {1.5, 0.0}, %{in_love: 600})
    step(ctx, 120)

    bodies = for {_, %{kind: :mob, body: body}} <- store(ctx).entries, do: body
    assert Enum.count(bodies, &(&1.data.age < 0)) == 1
    assert Enum.count(bodies, &(&1.data.age > 0)) == 2
    assert Enum.any?(store(ctx).entries, fn {_, e} -> e.kind == :orb end)
  end

  # The M3 gate's turtles never bred.
  test "two turtles in love breed: one carries an egg", ctx do
    summon(ctx, "minecraft:turtle", <<6::128>>, {0.0, 0.0}, %{in_love: 600})
    summon(ctx, "minecraft:turtle", <<7::128>>, {1.5, 0.0}, %{in_love: 600})
    step(ctx, 200)

    bodies = for {_, %{kind: :mob, body: body}} <- store(ctx).entries, do: body
    assert Enum.count(bodies, & &1.data.has_egg) == 1
  end

  # VMC-043k3: what a frog eats is gone at once and leaves its variant's
  # froglight; one beyond a small cube's size is no food.
  test "a cold frog eats a small magma cube, which leaves a verdant froglight", ctx do
    summon(ctx, "minecraft:frog", <<11::128>>, {0.0, 0.0}, %{variant: "minecraft:cold"})
    {x, z} = ctx.at
    {:ok, cube} = Valimc.Native.mob_section_fresh_sized("minecraft:magma_cube", 1, 0.0)
    {:ok, cube} = Body.restore(cube)
    record = Store.body_record(cube, <<12::128>>, {x + 2.0, 64.0, z + 1.0})
    :ok = Region.drop_items(ctx.owner, [record])

    light = Valimc.Protocol.ItemTypes.id("minecraft:verdant_froglight")

    left = fn ->
      for {_, %{kind: :item, stack: stack}} <- store(ctx).entries, do: stack.item_id
    end

    assert Enum.any?(1..60, fn _ ->
             step(ctx, 10)
             left.() == [light]
           end)

    assert {:error, _} = Store.find(store(ctx), <<12::128>>)
  end

  test "frogs that bred lay their spawn on still water", ctx do
    {x, z} = ctx.at
    {bx, bz} = {floor(x), floor(z)}

    for dx <- 2..4, dz <- -1..2 do
      Valimc.TestBlocks.set({bx + dx, 63, bz + dz}, Valimc.Data.Blocks.default_state("water"))
      Valimc.TestBlocks.set({bx + dx, 62, bz + dz}, Valimc.Data.Blocks.default_state("stone"))
    end

    summon(ctx, "minecraft:frog", <<13::128>>, {-2.0, 0.0}, %{in_love: 600})
    summon(ctx, "minecraft:frog", <<14::128>>, {-0.5, 0.0}, %{in_love: 600})
    spawn = Valimc.Data.Blocks.default_state("frogspawn")
    cells = for dx <- 2..4, dz <- -1..2, do: {bx + dx, 64, bz + dz}

    assert Enum.any?(1..200, fn _ ->
             step(ctx, 10)
             Enum.any?(cells, &(Valimc.TestBlocks.get(&1) == spawn))
           end)

    # No child: a frog is never a baby.
    assert Enum.count(store(ctx).entries, &match?({_, %{kind: :mob}}, &1)) == 2
  end

  # VMC-043k4: two to five tadpoles hatch in the water below, for good.
  test "frogspawn on still water hatches tadpoles", ctx do
    {x, z} = ctx.at
    {bx, bz} = {floor(x), floor(z)}
    pond(ctx)
    assert run(ctx, "setblock #{bx} 64 #{bz} frogspawn") =~ "Changed the block"
    step(ctx, 3_600)
    assert mobs(ctx) == []
    step(ctx, 8_402)

    assert Valimc.TestBlocks.get({bx, 64, bz}) == Valimc.Data.Blocks.default_state("air")
    tadpoles = for {_, %{kind: :mob, body: body, entity: e}} <- store(ctx).entries, do: {body, e}
    assert length(tadpoles) in 2..5

    for {body, e} <- tadpoles do
      assert body.type == "minecraft:tadpole" and body.persistent
      assert abs(e.x - x) < 1.5 and abs(e.z - z) < 1.5 and floor(e.y) == 63
    end
  end

  test "a grown tadpole becomes a frog that stays", ctx do
    summon(ctx, "minecraft:tadpole", <<15::128>>, {0.0, 0.0}, %{age: 23_990})
    step(ctx, 12)

    assert [%{body: %{type: "minecraft:frog", persistent: true}}] = mobs(ctx)
  end

  test "a tadpole goes into a water bucket with its age", ctx do
    data = %{age: 700, age_locked: true}
    summon(ctx, "minecraft:tadpole", <<16::128>>, {0.0, 0.0}, data)
    bucket = ItemStack.new("minecraft:water_bucket")
    request = %{item: bucket, infinite: false, player: <<9::128>>}

    assert {:ok, %{hand: {:capture, stack}}} =
             Region.interact_entity(ctx.owner, <<16::128>>, request)

    assert stack.item_id == Valimc.Protocol.ItemTypes.id("minecraft:tadpole_bucket")
    {:compound, saved} = stack.components["minecraft:bucket_entity_data"]
    assert %{"Age" => {:int, 700}, "AgeLocked" => {:byte, 1}} = saved
    assert mobs(ctx) == []
  end

  test "sand that falls through frogspawn breaks it", ctx do
    {x, z} = ctx.at
    {bx, bz} = {floor(x), floor(z)}
    pond(ctx)
    run(ctx, "setblock #{bx} 64 #{bz} frogspawn")
    run(ctx, "setblock #{bx} 68 #{bz} sand")
    step(ctx, 30)

    assert Valimc.TestBlocks.get({bx, 64, bz}) == Valimc.Data.Blocks.default_state("air")
    assert Valimc.TestBlocks.get({bx, 63, bz}) == Valimc.Data.Blocks.default_state("sand")
    assert mobs(ctx) == []
  end

  # Still water where the grass was, on stone.
  defp pond(ctx) do
    {x, z} = ctx.at

    for dx <- -1..1, dz <- -1..1 do
      at = fn y -> {floor(x) + dx, y, floor(z) + dz} end
      Valimc.TestBlocks.set(at.(63), Valimc.Data.Blocks.default_state("water"))
      Valimc.TestBlocks.set(at.(62), Valimc.Data.Blocks.default_state("stone"))
    end
  end

  defp run(ctx, input) do
    {x, z} = ctx.at
    source = %{Valimc.Commands.Source.rcon() | dimension: :overworld, position: {x, 64.0, z}}
    Valimc.Commands.run(source, input)
    Valimc.Commands.Source.collect(source)
  end

  defp mobs(ctx), do: for({_, %{kind: :mob} = entry} <- store(ctx).entries, do: entry)

  # The VMC-083 client run's stray cat never took the cod it was offered.
  test "a stray cat takes the raw cod it is offered", ctx do
    summon(ctx, "minecraft:cat", <<8::128>>, {0.0, 0.0})
    request = %{item: ItemStack.new("minecraft:cod"), infinite: false, player: <<9::128>>}

    assert {:ok, %{hand: {:use, 1}, swing: true}} =
             Region.interact_entity(ctx.owner, <<8::128>>, request)
  end

  test "shears shear a sheep's wool onto the ground and turn a mooshroom into a cow", ctx do
    summon(ctx, "minecraft:sheep", <<3::128>>, {0.0, 0.0}, %{color: 4})
    summon(ctx, "minecraft:mooshroom", <<4::128>>, {3.0, 0.0})
    request = %{item: ItemStack.new("minecraft:shears"), infinite: false, player: <<9::128>>}

    assert {:ok, %{hand: {:wear, 1}, swing: true}} =
             Region.interact_entity(ctx.owner, <<3::128>>, request)

    assert {:ok, %{hand: {:wear, 1}}} = Region.interact_entity(ctx.owner, <<4::128>>, request)

    entries = Map.values(store(ctx).entries)
    wool = Valimc.Protocol.ItemTypes.id("minecraft:yellow_wool")
    assert Enum.any?(entries, &match?(%{kind: :item, stack: %{item_id: ^wool}}, &1))
    assert Enum.count(entries, &match?(%{kind: :item}, &1)) >= 6

    types = for %{kind: :mob, body: body} <- entries, do: body.type
    assert Enum.sort(types) == ["minecraft:cow", "minecraft:sheep"]
    assert {:error, _} = Store.find(store(ctx), <<4::128>>)
  end

  # VMC-043c3: a fence takes the player's leashed mobs onto its knot; the
  # knot gives them back; a broken knot's mob drops its lead.
  test "a fence knot holds a player's cow, gives it back, and breaks", ctx do
    {x, z} = ctx.at
    fence = {floor(x) + 2, 64, floor(z)}
    Valimc.TestBlocks.set(fence, Valimc.Data.Blocks.default_state("oak_fence"))
    player = <<9::128>>
    summon(ctx, "minecraft:cow", <<5::128>>, {0.0, 0.0})
    {fx, fy, fz} = fence

    request = %{
      item: ItemStack.new("minecraft:lead"),
      infinite: false,
      player: player,
      sneaking: false,
      holder: %{id: 70, x: x + 1.0, y: 64.0, z: z, width: 0.6, height: 1.8}
    }

    assert {:ok, %{hand: {:use, 1}, swing: true}} =
             Region.interact_entity(ctx.owner, <<5::128>>, request)

    grant = %{
      kind: :open,
      mode: :survival,
      eye: {x, 65.62, z},
      expires: System.monotonic_time(:millisecond) + 5000,
      hand: :main,
      player: player,
      secondary: false,
      main: false,
      off: false
    }

    assert Region.menu(ctx.owner, self(), fence, grant) == :swing

    [{knot_id, knot}] =
      for {id, %{body: %{type: "minecraft:leash_knot"}} = e} <- store(ctx).entries, do: {id, e}

    assert {knot.entity.x, knot.entity.y, knot.entity.z} == {fx * 1.0, fy * 1.0, fz * 1.0}
    assert cow(ctx).mob.leash.holder == {:knot, fence} and cow(ctx).mob.leash.id == knot_id

    # The knot gives the cow back to the player; empty, it goes.
    assert {:ok, _} = Region.interact_knot(ctx.owner, knot.entity.uuid, %{request | item: nil})
    assert cow(ctx).mob.leash.holder == {:player, player}

    refute Enum.any?(
             store(ctx).entries,
             &match?({_, %{body: %{type: "minecraft:leash_knot"}}}, &1)
           )

    # Tied again, the knot breaks: the cow drops its lead on its next tick.
    assert Region.menu(ctx.owner, self(), fence, grant) == :swing
    [knot] = for {_, %{body: %{type: "minecraft:leash_knot"}} = e} <- store(ctx).entries, do: e
    hit = %{source: Valimc.Living.DamageSource.new(:player_attack), amount: 0.0, attacker: nil}
    assert {:ok, _} = Region.hurt_entity(ctx.owner, knot.entity.uuid, hit)
    step(ctx, 1)
    assert cow(ctx).mob.leash == nil
    lead = Valimc.Protocol.ItemTypes.id("minecraft:lead")

    assert Enum.any?(store(ctx).entries, fn {_, e} ->
             match?(%{kind: :item, stack: %{item_id: ^lead}}, e)
           end)
  end

  defp cow(ctx) do
    {:ok, {_, id, _}} = Store.find(store(ctx), <<5::128>>)
    Valimc.TestBodies.body(store(ctx).entries[id])
  end
end
