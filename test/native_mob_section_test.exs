defmodule Valimc.NativeMobSectionTest do
  @moduledoc """
  VMC-081d: a section's plain mobs live in its native section: its store
  keeps their rows, every action on them goes through the section, their
  records are the section's and persist, and they move between sections
  whole.
  """
  use ExUnit.Case, async: true
  alias Valimc.Entity.{Body, NativeBody, Store}
  alias Valimc.Living.DamageSource
  alias Valimc.Native
  alias Valimc.TestScope
  alias Valimc.World.Region

  setup do
    nonce = System.unique_integer([:positive])
    key = {65_000 + rem(nonce, 333) * 3, 2310}
    base = Path.join(System.tmp_dir!(), "valimc-native-mobs-#{nonce}")

    TestScope.isolate(TestScope.neighborhood(key),
      world_path: base,
      item_simulation: true,
      region_ticks: :manual,
      mob_goals: false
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

    east = {rx + 1, rz}
    Valimc.TestDisk.write(base, east, :items, %{records: []})
    {:ok, other} = Valimc.TestWorld.item_owner(east)
    edge = (rx + 1) * 128

    for x <- (edge - 4)..(edge + 3),
        z <- (z0 - 1)..(z0 + 1),
        do: Valimc.TestBlocks.set({x, 63, z}, stone)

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

    %{key: key, owner: owner, other: other, east: east, edge: edge, at: {x0 + 0.5, z0 + 0.5}}
  end

  test "a geyser throws up what is slower than its limit and softens its fall (VMC-045d)" do
    Valimc.Entity.MobFacts.install!()
    {:ok, body} = Body.new("minecraft:cow")
    ref = Native.mob_section_new(0, 0)

    Native.mob_section_insert(
      ref,
      [{1, Store.body_record(body, <<1::128>>, {1.5, 64.0, 2.5})}],
      true
    )

    force = Valimc.Blocks.PotentSulfur.force()

    push = fn speed ->
      {:ok, _} = Native.mob_section_push(ref, 1, {0.0, speed, 0.0})
      {:ok, {thrown, _, _}} = Native.mob_section_effect(ref, 1, {:geyser, 0.5})
      {_, row, _, _} = Native.mob_section_body(ref, 1)
      {thrown, elem(row.velocity, 1)}
    end

    assert push.(0.0) == {true, force}
    assert push.(0.5 - force) == {false, 0.5}
    assert push.(-1.0) == {true, -0.5 + force}
  end

  test "the timers of several sections in one call tell what each tells alone" do
    Valimc.Entity.MobFacts.install!()
    {:ok, body} = Body.new("minecraft:cow")

    # The second section's cow dies, the third's chunk does not tick, and there
    # are enough sections for more than one thread.
    make = fn ->
      for id <- 1..100, x = (id - 1) * 2 do
        ref = Native.mob_section_new(x, 0)
        at = {x * 128 + 1.5, 64.0, 2.5}
        Native.mob_section_insert(ref, [{id, Store.body_record(body, <<id::128>>, at)}], true)
        if id in [2, 3], do: {:ok, _} = Native.mob_section_kill(ref, id)
        {ref, if(id == 3, do: 0, else: 1)}
      end
    end

    {alone, together} = {make.(), make.()}
    keys = [:first, :second, :third | Enum.to_list(4..100)]

    calls =
      for {key, {ref, mask}} <- Enum.zip(keys, together),
          do: {key, %Valimc.Entity.NativeMobs{ref: ref}, mask}

    told =
      for tick <- 1..21 do
        each =
          for {key, {ref, mask}} <- Enum.zip(keys, alone),
              told = Native.mob_section_age_tick(ref, tick, mask, -64.0),
              told != [],
              into: %{},
              do: {key, told}

        assert Valimc.Entity.NativeMobs.age_all(calls, tick, -64) == each
        each
      end

    # Its poof, then its end.
    assert [%{second: [{2, _, [_], false}]}, %{second: [{2, _, _, true}]}] =
             told |> Enum.drop(1) |> Enum.filter(&(&1 != %{})) |> Enum.take(2)
  end

  test "which places have a mob near them is what their positions say" do
    Valimc.Entity.MobFacts.install!()
    {:ok, body} = Body.new("minecraft:cow")
    :rand.seed(:exsss, {1, 2, 3})

    spot = fn by ->
      {by + :rand.uniform() * 128, 60 + :rand.uniform() * 20, :rand.uniform() * 40}
    end

    mobs = for section <- [0, 1], do: for(_ <- 1..40, do: spot.(section * 128))

    refs =
      for {places, section} <- Enum.with_index(mobs) do
        ref = Native.mob_section_new(section, 0)
        ids = Enum.with_index(places, section * 100 + 1)

        Native.mob_section_insert(
          ref,
          for({at, id} <- ids, do: {id, Store.body_record(body, <<id::128>>, at)}),
          true
        )

        ref
      end

    places = [{1000.0, 64.0, 0.0} | for(_ <- 1..300, do: spot.(:rand.uniform() * 130 - 5))]

    expected =
      for {x, y, z} <- places do
        Enum.any?(Enum.concat(mobs), fn {ox, oy, oz} ->
          abs(ox - x) < 7.0 and abs(oy - y) < 7.0 and abs(oz - z) < 7.0
        end)
      end

    assert true in expected and false in expected
    assert Native.mob_sections_beside(refs, places, 7.0) == expected
    assert Native.mob_sections_beside([], places, 7.0) == List.duplicate(false, 301)
  end

  test "mobs join on either scheduler alike, and a villager weighs two" do
    Valimc.Entity.MobFacts.install!()

    entries =
      for {type, n} <- Enum.with_index(~w(minecraft:cow minecraft:villager minecraft:zombie), 1) do
        {:ok, body} = Body.new(type)
        {n, Store.body_record(body, <<n::128>>, {n + 0.5, 64.0, 2.5})}
      end

    [normal, dirty] =
      for name <- [:mob_section_insert, :mob_section_insert_dirty] do
        ref = Native.mob_section_new(0, 0)
        joined = apply(Native, name, [ref, entries, true])
        assert Native.mob_section_weight(ref) == 4
        {joined, for({n, _} <- entries, do: Native.mob_section_body(ref, n))}
      end

    assert normal == dirty
    assert {{:ok, [_, _, _]}, _} = normal
  end

  # A screaming goat's flags were once written as numbers, which took down its region.
  test "all a mob may show its watchers encodes, whatever its flags" do
    Valimc.Entity.MobFacts.install!()

    shown =
      for type <- Valimc.Data.EntityTypes.names(),
          Body.modelled?(type) and Body.kind(type) == :mob and type != "minecraft:player" do
        {:ok, body} = Body.new(type)
        flips = for {key, value} <- body.data, is_boolean(value), do: {key, not value}

        for data <- [body.data | Enum.map(flips, fn {k, v} -> Map.put(body.data, k, v) end)] do
          record = Store.body_record(%{body | data: data}, <<1::128>>, {1.5, 64.0, 2.5})
          {:ok, {_, row, _}} = Native.mob_section_row(record)
          values = elem(row.shown, 0)

          # A wither's bar goes beside them, in packets of its own.
          for {field, value, default} <- values,
              field != :boss_bar,
              one <- [value, default],
              one != nil do
            assert {_, _} = Valimc.Protocol.EntityPackets.metadata(5, [{field, one}])
            field
          end
        end
      end

    assert MapSet.subset?(
             MapSet.new([
               :goat_screaming,
               :goat_left_horn,
               :wolf_variant,
               :spider_flags,
               :wither_target_a
             ]),
             shown |> List.flatten() |> MapSet.new()
           )
  end

  defp summon(ctx, type, uuid, position) do
    {:ok, body} = Body.new(type)
    :ok = Region.drop_items(ctx.owner, [Store.body_record(body, uuid, position)])
  end

  defp store(ctx), do: Valimc.TestRegion.section(ctx.owner).entities.store

  defp entry(ctx, uuid) do
    store = store(ctx)
    {:ok, {_, id, _}} = Store.find(store, uuid)
    store.entries[id]
  end

  defp step(ctx, ticks) do
    {pid, _} = ctx.owner
    TestScope.simulate(pid, ctx.key)
    for _ <- 1..ticks, do: Region.step({pid, nil}, 1)
  end

  defp hit(amount) do
    player = %{
      uuid: <<77::128>>,
      entity_id: 999_999,
      player: true,
      type: "minecraft:player",
      mainhand: nil
    }

    %{
      source: DamageSource.new(:player_attack),
      amount: amount,
      attacker: player,
      direct: player,
      position: nil
    }
  end

  test "a plain mob is native: it falls, lands and is published from its row", ctx do
    {x, z} = ctx.at
    summon(ctx, "minecraft:wolf", <<1::128>>, {x, 70.0, z})
    e = entry(ctx, <<1::128>>)
    assert Store.native_entry?(e)
    assert %NativeBody{type: "minecraft:wolf", alive: true} = e.body
    step(ctx, 30)
    e = entry(ctx, <<1::128>>)
    assert e.entity.y == 64.0 and e.body.on_ground
    # Three blocks past its safe distance: three points of its eight.
    record = Store.record(e)
    assert record.mob.living.health.value == 5.0
    assert record.type == "minecraft:wolf" and record.x == x
    # Its view publishes its row.
    view = store(ctx).views[e.entity.entity_id]
    assert view.body == e.body and view.alive
  end

  test "a mob that stands still falls once what it stands on goes, and floats in what comes",
       ctx do
    {x, z} = ctx.at
    {bx, bz} = {floor(x), floor(z)}
    summon(ctx, "minecraft:wolf", <<1::128>>, {x, 64.0, z})
    step(ctx, 30)
    y = fn -> entry(ctx, <<1::128>>).entity.y end
    assert y.() == 64.0

    # Water flows over it: its motion there is another's.
    Valimc.TestBlocks.set({bx, 64, bz}, Valimc.Data.Blocks.default_state("water"))
    step(ctx, 20)
    assert Store.record(entry(ctx, <<1::128>>)).mob.motion.water > 0.0
    Valimc.TestBlocks.set({bx, 64, bz}, 0)
    step(ctx, 60)

    for dx <- -3..3, dz <- -3..3, do: Valimc.TestBlocks.set({bx + dx, 63, bz + dz}, 0)
    step(ctx, 10)
    assert y.() < 64.0
  end

  test "a player's hit, a name tag and /kill go through its section", ctx do
    {x, z} = ctx.at
    summon(ctx, "minecraft:goat", <<2::128>>, {x, 64.0, z})
    step(ctx, 1)

    assert {:ok, %{hurt: true, full: true, previous: 10.0, health: 7.0}} =
             Region.hurt_entity(ctx.owner, <<2::128>>, hit(3.0))

    e = entry(ctx, <<2::128>>)
    assert Store.record(e).mob.living.health.value == 7.0
    assert Enum.any?(e.events, fn {_, packet} -> is_tuple(packet) end)

    name = Valimc.Text.literal("Billy")
    assert :ok = Region.name_entity(ctx.owner, <<2::128>>, name)
    e = entry(ctx, <<2::128>>)
    assert e.body.custom_name == name and e.body.persistent
    assert Store.record(e).custom_name == name

    assert {:ok, 1} = Region.kill_entities(ctx.owner, [<<2::128>>])
    refute entry(ctx, <<2::128>>).body.alive
    # Its death animation ends and it leaves.
    step(ctx, 25)
    assert {:error, _} = Store.find(store(ctx), <<2::128>>)
  end

  test "its tracker is native: each tick's frame holds what an Elixir tracker sends", ctx do
    alias Valimc.Entity.{Publication, Tracker, Tracking}
    {x, z} = ctx.at
    summon(ctx, "minecraft:wolf", <<9::128>>, {x, 70.0, z})
    id = entry(ctx, <<9::128>>).entity.entity_id
    section = Valimc.TestRegion.section(ctx.owner)
    tracker = Tracker.new_body(section.entities.store.views[id])
    last = elem(Publication.frames(section.publication, nil), 1)

    # Falling, landing, a hit (its events, then its health) and a name.
    {_, _, count} =
      Enum.reduce(1..40, {tracker, last, 0}, fn tick, {tracker, last, count} ->
        if tick == 20, do: Region.hurt_entity(ctx.owner, <<9::128>>, hit(2.0))
        if tick == 30, do: Region.name_entity(ctx.owner, <<9::128>>, Valimc.Text.literal("Rex"))
        step(ctx, 1)
        section = Valimc.TestRegion.section(ctx.owner)
        # What its owner published last names no events (`Tracking`).
        %{events: events} = section.entities.store.views[id]
        view = %{Publication.view(section.publication, id) | events: events}
        {tracker, expected} = Tracker.tick_body(tracker, view)
        {:ok, newest, frames} = Publication.frames(section.publication, last)

        sent =
          for {_, frame} <- frames, {^id, packet} <- Tracking.decode(frame), do: packet

        assert sent == expected, "tick #{tick}"
        {tracker, newest, count + length(sent)}
      end)

    assert count >= 10
  end

  test "its records persist: a reloaded section has the same mob", ctx do
    {x, z} = ctx.at
    summon(ctx, "minecraft:goat", <<3::128>>, {x, 66.0, z})
    step(ctx, 10)
    before = Store.record(entry(ctx, <<3::128>>))
    {pid, _} = ctx.owner
    :ok = DynamicSupervisor.terminate_child(Valimc.RegionSupervisor, pid)
    {:ok, owner} = Valimc.TestWorld.item_owner(ctx.key)
    ctx = %{ctx | owner: owner}
    e = entry(ctx, <<3::128>>)
    assert Store.native_entry?(e)
    assert Store.record(e) == before
  end

  test "a teleport across the section line moves it whole to the sibling section", ctx do
    {_, z} = ctx.at
    summon(ctx, "minecraft:goat", <<4::128>>, {ctx.edge - 1.5, 64.0, z})
    step(ctx, 2)
    target = {ctx.edge + 1.5, 64.0, z}
    assert :ok = Region.move_entity(ctx.owner, <<4::128>>, target, {90.0, 0.0})

    found =
      Valimc.TestWait.until(fn ->
        Enum.find_value(Valimc.TestWorld.registered(ctx.east), fn {pid, _} ->
          store = Valimc.TestRegion.section(pid, ctx.east).entities.store

          case Store.find(store, <<4::128>>) do
            {:ok, {_, id, _}} -> store.entries[id]
            _ -> nil
          end
        end)
      end)

    assert Store.native_entry?(found)
    record = Store.record(found)
    assert {record.x, record.y, record.z} == target
    assert record.rotation == {90.0, 0.0, 90.0}
    assert {:error, _} = Store.find(store(ctx), <<4::128>>)
  end

  defp owner_of(key), do: key |> Valimc.TestWorld.registered() |> hd() |> elem(0)

  test "pushed across the section line, it moves to that section's owner whole", ctx do
    {_, z} = ctx.at
    {:ok, body} = Body.new("minecraft:armadillo")
    body = %{body | velocity: {1.2, 0.0, 0.0}, on_ground: true}

    :ok =
      Region.drop_items(ctx.owner, [
        Store.body_record(body, <<7::128>>, {ctx.edge - 0.6, 64.0, z})
      ])

    find = fn key ->
      Enum.find_value(Valimc.TestWorld.registered(key), fn {pid, _} ->
        store = Valimc.TestRegion.section(pid, key).entities.store

        case Store.find(store, <<7::128>>) do
          {:ok, {_, id, _}} -> store.entries[id]
          _ -> nil
        end
      end)
    end

    found =
      Valimc.TestWait.until(fn ->
        for key <- [ctx.key, ctx.east], {pid, _} <- Valimc.TestWorld.registered(key) do
          TestScope.simulate(pid, key)
          Region.step({pid, nil}, 1)
        end

        find.(ctx.east)
      end)

    assert Store.native_entry?(found)
    assert found.entity.x > ctx.edge
    assert Store.record(found).type == "minecraft:armadillo"

    # Its section counts the handoff too: who sees it goes by the newer.
    <<_::40, _range::16, generation::64, _::binary>> =
      Valimc.Entity.Publication.sights(
        Valimc.TestRegion.section(owner_of(ctx.east), ctx.east).publication,
        Valimc.Data.Grid.chunk_key(found.entity.x, found.entity.z)
      )

    assert found.hops > 0 and generation == found.hops
    assert find.(ctx.key) == nil
  end

  test "a teleport to another group's section hands it off durably", ctx do
    {x, z} = ctx.at
    {rx, rz} = ctx.key
    far = {rx + 12, rz}
    base = Valimc.config(:world_path, ctx.key)

    TestScope.isolate(TestScope.neighborhood(far),
      world_path: base,
      item_simulation: true,
      region_ticks: :manual
    )

    Valimc.TestDisk.write(base, far, :items, %{records: []})
    {:ok, other} = Valimc.TestWorld.item_owner(far)
    on_exit(fn -> for {pid, _} <- Valimc.TestWorld.registered(far), do: TestScope.kill(pid) end)

    summon(ctx, "minecraft:llama", <<8::128>>, {x, 64.0, z})
    step(ctx, 1)
    native = store(ctx).native
    assert {1, _} = Valimc.Native.mob_section_info(native.ref)
    target = {(rx + 12) * 128 + 20.5, 70.0, z}
    assert :ok = Region.move_entity(ctx.owner, <<8::128>>, target, {45.0, 10.0})

    arrived =
      Valimc.TestWait.until(fn ->
        store = Valimc.TestRegion.section(other).entities.store

        case Store.find(store, <<8::128>>) do
          {:ok, {_, id, _}} -> store.entries[id]
          _ -> nil
        end
      end)

    assert Store.native_entry?(arrived)
    record = Store.record(arrived)
    assert {record.x, record.y, record.z} == target
    assert record.rotation == {45.0, 10.0, 45.0}
    assert record.hops == 1
    Valimc.TestWait.until(fn -> match?({0, _}, Valimc.Native.mob_section_info(native.ref)) end)
    assert {:error, _} = Store.find(store(ctx), <<8::128>>)
  end

  test "an explosion hurts and pushes it", ctx do
    {x, z} = ctx.at
    summon(ctx, "minecraft:sniffer", <<5::128>>, {x, 64.0, z})
    step(ctx, 1)

    tnt =
      Store.body_record(
        %{Body.primed_tnt(1) | velocity: {0.0, 0.0, 0.0}},
        <<6::128>>,
        {x + 1.0, 64.0, z}
      )

    :ok = Region.drop_items(ctx.owner, [tnt])
    step(ctx, 5)
    e = entry(ctx, <<5::128>>)
    record = Store.record(e)
    assert record.mob.living.health.value < 14.0
    {vx, _, _} = record.velocity
    assert vx != 0.0 or e.entity.x != x
  end
end
