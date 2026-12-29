defmodule Valimc.MobTravelRegionTest do
  @moduledoc "Mobs travel in their owner's entity phase (VMC-015i): they fall, land, are hurt and pushed."
  use ExUnit.Case, async: true
  alias Valimc.Entity.{Body, Store}
  alias Valimc.TestScope
  alias Valimc.World.Region

  setup ctx do
    nonce = System.unique_integer([:positive])
    key = {64_000 + rem(nonce, 333) * 3, 2300}
    base = Path.join(System.tmp_dir!(), "valimc-mob-travel-#{nonce}")

    TestScope.isolate(TestScope.neighborhood(key),
      world_path: base,
      item_simulation: true,
      region_ticks: :manual,
      # No goals: the tests move the mobs alone (VMC-041a), unless tagged.
      mob_goals: Map.get(ctx, :goals, false)
    )

    File.mkdir_p!(base)
    Valimc.TestDisk.write(base, key, :items, %{records: []})
    {:ok, owner} = Valimc.TestWorld.item_owner(key)
    {rx, rz} = key
    {x0, z0} = {rx * 128 + 8, rz * 128 + 8}
    stone = Valimc.Data.Blocks.default_state("stone")

    for x <- (x0 - 3)..(x0 + 3),
        z <- (z0 - 3)..(z0 + 3),
        do: Valimc.TestBlocks.set({x, 63, z}, stone)

    # A strip across the line to the eastern section.
    east = {rx + 1, rz}
    Valimc.TestDisk.write(base, east, :items, %{records: []})
    {:ok, other} = Valimc.TestWorld.item_owner(east)
    edge = (rx + 1) * 128

    for x <- (edge - 4)..(edge + 3),
        z <- (z0 - 1)..(z0 + 1),
        do: Valimc.TestBlocks.set({x, 63, z}, stone)

    on_exit(fn ->
      # Sections may have merged into one group, which can retire meanwhile.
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

    %{key: key, owner: owner, other: other, east: east, edge: edge, at: {x0 + 0.5, z0 + 0.5}}
  end

  defp summon(ctx, uuid, {x, y, z}) do
    # A husk: a zombie's body, and the sun does not burn it (VMC-043b).
    {:ok, body} = Body.new("minecraft:husk")
    :ok = Region.drop_items(ctx.owner, [Store.body_record(body, uuid, {x, y, z})])
  end

  defp entry(ctx, uuid) do
    store = Valimc.TestRegion.section(ctx.owner).entities.store
    {:ok, {_, id, _}} = Store.find(store, uuid)
    Valimc.TestBodies.entry(store.entries[id])
  end

  # One owner tick at a time: each moves the mobs once.
  defp step(ctx, ticks) do
    {pid, _} = ctx.owner
    TestScope.simulate(pid, ctx.key)
    for _ <- 1..ticks, do: Region.step({pid, nil}, 1)
  end

  test "a zombie falls six blocks, lands on the stone and takes vanilla's fall damage", ctx do
    {x, z} = ctx.at
    summon(ctx, <<1::128>>, {x, 70.0, z})
    step(ctx, 30)
    e = entry(ctx, <<1::128>>)
    assert e.entity.y == 64.0 and e.body.on_ground
    # Six blocks past a safe distance of three: three points (vanilla's fixture).
    assert e.body.mob.living.health.value == 17.0
    assert e.body.mob.motion.fall_distance == 0.0
  end

  test "a zombie falling onto farmland tramples it to dirt (VMC-039a)", ctx do
    {x, z} = ctx.at
    cell = {floor(x), 63, floor(z)}
    Valimc.TestBlocks.set(cell, Valimc.Data.Blocks.default_state("farmland"))
    summon(ctx, <<1::128>>, {x, 70.0, z})
    step(ctx, 30)
    assert Valimc.TestBlocks.get(cell) == Valimc.Data.Blocks.default_state("dirt")
  end

  # VMC-097j: Frost Walker is anyone's who wears it (`onChangedBlock`).
  test "a husk in Frost Walker boots freezes the still water about it", ctx do
    {x, z} = ctx.at
    {cx, cz} = {floor(x), floor(z)}
    water = Valimc.Data.Blocks.default_state("water")
    flowing = Valimc.Data.Blocks.state("water", %{"level" => "2"})
    ice = Valimc.Data.Blocks.state("frosted_ice", %{"age" => "0"})
    cells = for dx <- -4..4, dz <- -4..4, {dx, dz} != {0, 0}, do: {cx + dx, 63, cz + dz}
    # Nothing flows: only the owner's own ticks move it, and none run yet.
    for cell <- cells, do: Valimc.TestBlocks.set(cell, water)
    Valimc.TestBlocks.set({cx + 1, 63, cz}, flowing)
    Valimc.TestBlocks.set({cx, 64, cz + 2}, Valimc.Data.Blocks.default_state("stone"))

    boots = Valimc.Protocol.ItemStack.new("iron_boots")
    boots = %{boots | components: %{"minecraft:enchantments" => %{"minecraft:frost_walker" => 1}}}
    {:ok, body} = Body.new("minecraft:husk")
    body = put_in(body.mob.equipment[:feet], boots)
    body = %{body | on_ground: true}

    # Not where mobs may not grief.
    on_exit(fn -> Valimc.World.GameRules.set(:mob_griefing, true) end)
    Valimc.World.GameRules.set(:mob_griefing, false)
    :ok = Region.drop_items(ctx.owner, [Store.body_record(body, <<2::128>>, {x, 64.0, z})])
    step(ctx, 1)
    for cell <- cells, do: assert(Valimc.TestBlocks.get(cell) != ice)
    Valimc.World.GameRules.set(:mob_griefing, true)

    :ok = Region.drop_items(ctx.owner, [Store.body_record(body, <<1::128>>, {x, 64.0, z})])
    step(ctx, 1)

    # Three blocks about it (`ReplaceDisk`), but for what flows or is covered.
    for {bx, _, bz} = cell <- cells do
      near = (bx + 0.5 - x) ** 2 + (bz + 0.5 - z) ** 2 < 9.0
      frozen = near and cell not in [{cx + 1, 63, cz}, {cx, 63, cz + 2}]
      assert {cell, Valimc.TestBlocks.get(cell) == ice} == {cell, frozen}
    end
  end

  # The M3 gate's second owner crash: the crack's sound named source
  # "blocks", which the protocol does not know (vanilla's is "block").
  test "a cow standing on turtle eggs cracks them and its owner lives on", ctx do
    {x, z} = ctx.at
    cell = {floor(x), 64, floor(z)}
    eggs = Valimc.Data.Blocks.default_state("turtle_egg")
    Valimc.TestBlocks.set(cell, eggs)
    {:ok, cow} = Body.new("minecraft:cow")
    :ok = Region.drop_items(ctx.owner, [Store.body_record(cow, <<1::128>>, {x, 65.0, z})])
    {pid, _} = ctx.owner

    Valimc.TestWait.until(
      fn ->
        step(ctx, 20)
        Valimc.TestBlocks.get(cell) != eggs
      end,
      30_000
    )

    assert Process.alive?(pid)
  end

  # The M3 gate's vanishing mobs: a death in a mob's own tick (a fall, the
  # sun, rain) left no drops.
  test "a sheep that dies of its fall drops its loot", ctx do
    {x, z} = ctx.at
    {:ok, sheep} = Body.new("minecraft:sheep")
    :ok = Region.drop_items(ctx.owner, [Store.body_record(sheep, <<1::128>>, {x, 100.0, z})])
    mutton = Valimc.Protocol.ItemTypes.id("mutton")

    # About 72 ticks: the fall, the death and its removal; a loaded host's
    # owner may skip a step, so step until it is gone.
    Valimc.TestWait.until(
      fn ->
        step(ctx, 20)
        store = Valimc.TestRegion.section(ctx.owner).entities.store
        match?({:error, _}, Store.find(store, <<1::128>>))
      end,
      30_000
    )

    store = Valimc.TestRegion.section(ctx.owner).entities.store
    assert Enum.any?(store.entries, &match?({_, %{kind: :item, stack: %{item_id: ^mutton}}}, &1))
  end

  test "mobs with a loot table and seed of their own leave what those give (VMC-097d)", ctx do
    {x, z} = ctx.at
    {:ok, sheep} = Body.new("minecraft:sheep")
    own = ~s({DeathLootTable:"minecraft:entities/iron_golem",DeathLootTableSeed:77L})

    :ok =
      Region.drop_items(
        ctx.owner,
        for(
          {n, at} <- [{1, -2.0}, {2, 2.0}],
          do: Store.body_record(%{sheep | preserved: own}, <<n::128>>, {x + at, 100.0, z})
        )
      )

    items = fn ->
      store = Valimc.TestRegion.section(ctx.owner).entities.store
      for {_, %{kind: :item, stack: stack}} <- store.entries, do: {stack.item_id, stack.count}
    end

    Valimc.TestWait.until(
      fn ->
        step(ctx, 20)
        length(items.()) >= 2
      end,
      30_000
    )

    iron = Valimc.Protocol.ItemTypes.id("iron_ingot")
    table = "minecraft:entities/iron_golem"
    {:ok, drawn} = Valimc.Blocks.Loot.entity_drops(table, 77, {x, 64.0, z}, %{})
    [{^iron, count}] = for stack <- drawn, stack.item_id == iron, do: {iron, stack.count}
    poppies = for stack <- drawn, stack.item_id != iron, do: {stack.item_id, stack.count}
    expected = [{iron, count} | poppies]
    assert Enum.sort(Enum.uniq(items.())) == Enum.sort(expected)
  end

  # The M3 gate's trader stayed invisible by day (VMC-083).
  @tag goals: true
  test "an invisible wandering trader drinks milk by day", ctx do
    {x, z} = ctx.at
    {:ok, trader} = Body.new("minecraft:wandering_trader")
    id = Valimc.Data.EffectTypes.id("invisibility")
    living = %{trader.mob.living | effects: %{id => [{9600, 0, false, true, true}]}}

    trader = %{
      trader
      | mob: %{trader.mob | living: living},
        data: %{trader.data | invisible: true}
    }

    :ok = Region.drop_items(ctx.owner, [Store.body_record(trader, <<1::128>>, {x, 64.0, z})])
    step(ctx, 60)
    e = entry(ctx, <<1::128>>)
    assert e.body.mob.living.effects == %{} and not e.body.data.invisible
  end

  test "two overlapping zombies push each other apart", ctx do
    {x, z} = ctx.at
    summon(ctx, <<1::128>>, {x, 64.0, z})
    summon(ctx, <<2::128>>, {x + 0.2, 64.0, z + 0.1})
    step(ctx, 20)
    a = entry(ctx, <<1::128>>).entity
    b = entry(ctx, <<2::128>>).entity
    # Pushed until their boxes no longer overlap (0.6 wide).
    assert (b.x - a.x) ** 2 + (b.z - a.z) ** 2 > 0.36
  end

  test "a zombie told to move walks toward its target", ctx do
    {x, z} = ctx.at
    summon(ctx, <<1::128>>, {x - 2.0, 64.0, z})

    for _ <- 1..20 do
      store = Valimc.TestRegion.section(ctx.owner).entities.store
      {:ok, {_, id, _}} = Store.find(store, <<1::128>>)
      target = {x + 2.0, 64.0, z}

      # The AI's place (VMC-041a): navigation sets the wanted position.
      Valimc.TestRegion.replace_section(ctx.owner, fn section ->
        store = Valimc.TestBodies.set(section.entities.store, id, {:move_to, target, 1.0})
        put_in(section.entities.store, store)
      end)

      step(ctx, 1)
    end

    e = entry(ctx, <<1::128>>)
    assert e.entity.x > x - 1.0 and e.body.yaw == 270.0
  end

  test "a zombie walking across a section line moves to that section's owner", ctx do
    {_, z} = ctx.at
    summon(ctx, <<1::128>>, {ctx.edge - 1.5, 64.0, z})
    target = {ctx.edge + 2.5, 64.0, z}

    # Whichever group owns each section now (the regionizer may merge them).
    find = fn key ->
      Enum.find_value(Valimc.TestWorld.registered(key), fn {pid, _} ->
        store = Valimc.TestRegion.section(pid, key).entities.store

        case Store.find(store, <<1::128>>) do
          {:ok, {_, id, _}} -> {pid, id}
          _ -> nil
        end
      end)
    end

    Valimc.TestWait.until(fn ->
      case find.(ctx.key) do
        {pid, id} ->
          Valimc.TestRegion.replace_section(
            pid,
            fn section ->
              store = Valimc.TestBodies.set(section.entities.store, id, {:move_to, target, 1.0})
              put_in(section.entities.store, store)
            end,
            ctx.key
          )

          for key <- [ctx.key, ctx.east], {pid, _} <- Valimc.TestWorld.registered(key) do
            TestScope.simulate(pid, key)
            Region.step({pid, nil}, 1)
          end

          false

        nil ->
          find.(ctx.east)
      end
    end)
  end

  # Both sections are one group's, so the golem leaves its section at once;
  # the blow is still that section's to deal.
  @tag goals: true
  test "a golem's blow lands on the tick it crosses a section line", ctx do
    {_, z} = ctx.at

    # The regionizer merges the neighbours' groups.
    pid =
      Valimc.TestWait.until(fn ->
        {a, _, _} = Valimc.TestWorld.lookup(ctx.key)
        match?({^a, _, _}, Valimc.TestWorld.lookup(ctx.east)) && a
      end)

    for key <- [ctx.key, ctx.east], do: TestScope.simulate(pid, key)

    {:ok, owner} = Valimc.TestWorld.existing_owner(ctx.key)
    {:ok, golem} = Body.new("minecraft:iron_golem")
    {:ok, husk} = Body.new("minecraft:husk")
    husk = put_in(husk.mob.no_ai, true)

    :ok =
      Region.drop_items(owner, [
        Store.body_record(golem, <<1::128>>, {ctx.edge - 0.5, 64.0, z}),
        Store.body_record(husk, <<2::128>>, {ctx.edge - 2.0, 64.0, z})
      ])

    find = fn uuid ->
      Enum.find_value([ctx.key, ctx.east], fn key ->
        store = Valimc.TestRegion.section(pid, key).entities.store

        case Store.find(store, uuid) do
          {:ok, {_, id, _}} -> {key, store.entries[id]}
          _ -> nil
        end
      end)
    end

    change = fn {key, %{entity: %{entity_id: id}}}, fun ->
      Valimc.TestRegion.replace_section(
        pid,
        &put_in(&1.entities.store, fun.(&1.entities.store, id)),
        key
      )
    end

    Valimc.TestWait.until(fn ->
      # Pushed over the line on some ticks, always back: any other tick's
      # blow heals again.
      {from, %{entity: %{x: x, z: at_z}}} = golem = find.(<<1::128>>)
      side = if from == ctx.key, do: Enum.random([0.5, -0.5]), else: -0.5
      push = {:velocity, {ctx.edge + side - x, 0.0, z - at_z}}
      change.(golem, &Valimc.TestBodies.set(&1, &2, push))
      Region.step({pid, nil}, 1)

      {to, _} = find.(<<1::128>>)
      {_, entry} = husk = find.(<<2::128>>)
      hurt = Valimc.TestBodies.body(entry).mob.living.health.value < 20.0
      left = from == ctx.key and to == ctx.east

      if hurt and not left do
        full = &%{&1 | value: 20.0, cooldown: 0}
        healed = &update_in(&1.mob.living.health, full)
        change.(husk, &Valimc.TestBodies.replace(&1, &2, healed))
      end

      hurt and left
    end)
  end

  test "an endermite that lived its 2400 ticks leaves its owner; a persistent one stays (VMC-043e)",
       ctx do
    {x, z} = ctx.at

    for {uuid, persistent, dx} <- [{<<7::128>>, false, 0.0}, {<<8::128>>, true, 2.0}] do
      {:ok, body} = Body.new("minecraft:endermite")
      body = %{body | data: %{life: 2398}, mob: %{body.mob | persistent: persistent}}
      :ok = Region.drop_items(ctx.owner, [Store.body_record(body, uuid, {x + dx, 64.0, z})])
    end

    step(ctx, 1)
    assert entry(ctx, <<7::128>>).body.data.life == 2399
    step(ctx, 1)
    store = Valimc.TestRegion.section(ctx.owner).entities.store
    assert {:error, _} = Store.find(store, <<7::128>>)
    assert entry(ctx, <<8::128>>).body.data.life == 2398
  end

  test "NoAI endermites retain saved lifetime, expire, and do not outlive the limit through persistence",
       ctx do
    {x, z} = ctx.at

    for {n, life, persistent, offset} <- [
          {871, 2398, false, 0.0},
          {872, 2398, true, 2.0},
          {873, 2400, true, 4.0}
        ] do
      {:ok, body} = Body.new("minecraft:endermite")

      body = %{
        body
        | no_gravity: true,
          data: %{life: life},
          mob: %{body.mob | no_ai: true, persistent: persistent}
      }

      :ok =
        Region.drop_items(ctx.owner, [Store.body_record(body, <<n::128>>, {x + offset, 64.0, z})])
    end

    step(ctx, 1)
    assert entry(ctx, <<871::128>>).body.data.life == 2399
    saved = Store.record(entry(ctx, <<871::128>>))
    assert {:ok, reloaded} = Store.restore(ctx.key, [saved])
    [{_, restored}] = Map.to_list(reloaded.entries)
    assert restored.body.data.life == 2399
    assert restored.body.mob.no_ai

    assert {:error, _} =
             Store.find(Valimc.TestRegion.section(ctx.owner).entities.store, <<873::128>>)

    step(ctx, 1)

    assert {:error, _} =
             Store.find(Valimc.TestRegion.section(ctx.owner).entities.store, <<871::128>>)

    assert entry(ctx, <<872::128>>).body.data.life == 2398
  end

  test "a restored NoAI turtle drops one scute when its first tick reaches adulthood", ctx do
    {x, z} = ctx.at

    for {n, age, locked, offset} <- [
          {881, -1, false, 0.0},
          {882, -1, true, 2.0},
          {883, 0, false, 4.0}
        ] do
      {:ok, body} = Body.new("minecraft:turtle")

      body = %{
        body
        | data: %{body.data | age: age, age_locked: locked},
          mob: %{body.mob | no_ai: true}
      }

      saved = Store.body_record(body, <<n::128>>, {x + offset, 64.0, z})
      {:ok, restored} = Store.restore(ctx.key, [saved])
      [{_, entry}] = Map.to_list(restored.entries)
      :ok = Region.drop_items(ctx.owner, [Store.record(entry)])
    end

    scutes = fn ->
      for {_, %{kind: :item, stack: stack}} <-
            Valimc.TestRegion.section(ctx.owner).entities.store.entries,
          stack.item_id == Valimc.Protocol.ItemTypes.id("minecraft:turtle_scute"),
          do: stack.count
    end

    step(ctx, 1)
    assert entry(ctx, <<881::128>>).body.data.age == 0
    assert entry(ctx, <<882::128>>).body.data.age == -1
    assert entry(ctx, <<883::128>>).body.data.age == 0
    assert scutes.() == [1]
    step(ctx, 2)
    assert scutes.() == [1]
  end

  @tag goals: true
  test "a dolphin's background lookup survives unticked goals and is consumed after NoAI ends",
       ctx do
    assert Valimc.World.Spec.current().generator == :flat
    {x, z} = ctx.at
    water = Valimc.Data.Blocks.default_state("water")

    for a <- (floor(x) - 2)..(floor(x) + 2),
        b <- 64..66,
        c <- (floor(z) - 2)..(floor(z) + 2),
        do: Valimc.TestBlocks.set({a, b, c}, water)

    {:ok, body} = Body.new("minecraft:dolphin")
    body = %{body | no_gravity: true, data: %{body.data | got_fish: true}}
    uuid = <<884::128>>
    :ok = Region.drop_items(ctx.owner, [Store.body_record(body, uuid, {x, 64.0, z})])
    step(ctx, 1)
    Valimc.TestWait.until(fn -> Valimc.TestRegion.section(ctx.owner).mob_located != nil end)
    ready = Valimc.TestRegion.section(ctx.owner).mob_located
    assert {{^uuid, token}, {:error, :flat}} = ready
    # A request's number is any 64 bits, signed here (VMC-091: a dolphin
    # with a negative one crashed its group).
    assert is_integer(token)

    Valimc.TestRegion.replace_section(ctx.owner, fn state ->
      %{state | mob_located: {{<<885::128>>, -6_500_917_191_032_295_728}, {:ok, {1, 0, 2}}}}
    end)

    step(ctx, 1)

    Valimc.TestRegion.replace_section(ctx.owner, fn state -> %{state | mob_located: ready} end)

    no_ai = fn flag ->
      Valimc.TestRegion.replace_section(ctx.owner, fn state ->
        {:ok, {_, id, _}} = Store.find(state.entities.store, uuid)
        store = Valimc.TestBodies.set(state.entities.store, id, {:no_ai, flag})
        %{state | entities: %{state.entities | store: store}}
      end)
    end

    no_ai.(true)
    step(ctx, 3)
    # Its section keeps the answer its NoAI dolphin has not taken (VMC-081d).
    assert entry(ctx, uuid).body.data.got_fish
    no_ai.(false)
    step(ctx, 6)
    refute entry(ctx, uuid).body.data.got_fish
    assert Valimc.TestRegion.section(ctx.owner).mob_located == nil
    refute Valimc.World.Jobs.running?(Valimc.TestRegion.section(ctx.owner).jobs, :mob_locate)
  end

  @tag goals: true
  test "a guardian beams a squid: magic, then its bite (VMC-043e)", ctx do
    {x, z} = ctx.at
    {bx, bz} = {floor(x), floor(z)}
    water = Valimc.Data.Blocks.default_state("water")

    for wx <- (bx - 6)..(bx + 6),
        y <- 64..68,
        wz <- (bz - 2)..(bz + 2),
        do: Valimc.TestBlocks.set({wx, y, wz}, water)

    for {type, uuid, dx} <- [
          {"minecraft:guardian", <<13::128>>, -4.0},
          {"minecraft:squid", <<14::128>>, 4.0}
        ] do
      {:ok, body} = Body.new(type)
      :ok = Region.drop_items(ctx.owner, [Store.body_record(body, uuid, {x + dx, 65.0, z})])
    end

    bitten =
      Enum.find_value(1..300, fn _ ->
        step(ctx, 1)
        health = entry(ctx, <<14::128>>).body.mob.living.health.value
        if health < 10.0, do: health
      end)

    # Ten health less the beam's one and its attack's six, which the
    # beam's hurt cooldown cuts to five.
    assert bitten == 4.0
  end

  test "a shulker with nothing to hold teleports onto the floor (VMC-043e)", ctx do
    {x, z} = ctx.at
    {:ok, body} = Body.new("minecraft:shulker")
    :ok = Region.drop_items(ctx.owner, [Store.body_record(body, <<9::128>>, {x, 70.0, z})])

    landed =
      Enum.find_value(1..60, fn _ ->
        step(ctx, 1)
        %{entity: e, body: body} = entry(ctx, <<9::128>>)
        if e.y == 64.0, do: {e, body}
      end)

    assert {e, body} = landed
    assert body.data.attach_face == 0
    assert abs(e.x - x) <= 8.5 and abs(e.z - z) <= 8.5
  end

  test "a shulker's bullet hits a zombie for 4 and lifts it (VMC-043e)", ctx do
    {x, z} = ctx.at
    # A husk (the sun does not burn it), its goals off for the scope: a
    # `NoAI` mob would not travel, so the bullet could not lift it.
    {:ok, zombie} = Body.new("minecraft:husk")

    :ok =
      Region.drop_items(ctx.owner, [Store.body_record(zombie, <<10::128>>, {x + 3.0, 64.0, z})])

    step(ctx, 1)
    target = entry(ctx, <<10::128>>)

    seen = %{
      ref: {:mob, <<10::128>>},
      uuid: <<10::128>>,
      position: {target.entity.x, target.entity.y, target.entity.z},
      box: {x + 2.7, 64.0, z - 0.3, x + 3.3, 65.95, z + 0.3}
    }

    owner = %{uuid: <<11::128>>, id: 999_999, player: false, type: "minecraft:shulker"}
    air = fn _ -> Valimc.Data.Blocks.default_state("air") end

    bullet =
      Valimc.Entity.ShulkerBullet.new(owner, {x, 64.5, z}, seen, 1, <<12::128>>, air)

    :ok = Region.drop_items(ctx.owner, [Store.body_record(bullet, <<12::128>>, {x, 64.5, z})])

    hit =
      Enum.find_value(1..200, fn _ ->
        step(ctx, 1)
        %{body: body} = entry(ctx, <<10::128>>)
        if body.mob.living.health.value < 20.0, do: body
      end)

    # 4, less a zombie's armor of 2.
    assert hit.mob.living.health.value == Valimc.Data.Float32.round(20.0 - 3.936)
    assert hit.mob.living.effects[Valimc.Data.EffectTypes.id("levitation")]
  end
end
