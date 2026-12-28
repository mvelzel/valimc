defmodule Valimc.RaidRegionTest do
  @moduledoc """
  A raid in its group (VMC-044e1): made at a village by an omen, kept by its
  centre's section, its first wave spawned after the 300-tick cooldown as
  raiders of the raid (one of them its captain), and the raid and its
  raiders back after a restart, the raid without the parts vanilla does not
  save; a crash losing only the counters since the last checkpoint; a raid
  carried by a merge and a split; its reach staying in its group; and its
  bar's removal reaching a player who left.
  """
  use ExUnit.Case, async: false
  alias Valimc.Data.Blocks
  alias Valimc.Entity.{Body, Store}
  alias Valimc.TestScope
  alias Valimc.World.{Clock, Raids, Region, Regionizer}

  setup do
    nonce = System.unique_integer([:positive])
    key = {71_000 + rem(nonce, 111) * 9, 2903}
    base = Path.join(System.tmp_dir!(), "valimc-raid-#{nonce}")
    day = Clock.snapshot().clocks["minecraft:overworld"].total_ticks
    difficulty = elem(Clock.difficulty(), 0).level
    {rx, rz} = key
    # The section, its neighbours and a row east of it that tests load.
    scope = Enum.uniq(TestScope.neighborhood(key) ++ for(dx <- 2..6, do: {rx + dx, rz}))

    TestScope.isolate(scope,
      world_path: base,
      item_simulation: true,
      region_ticks: :manual
    )

    File.mkdir_p!(base)
    Valimc.TestDisk.write(base, key, :items, %{records: []})
    {x0, z0} = {rx * 128 + 64, rz * 128 + 64}
    stone = Blocks.default_state("stone")

    floor =
      for x <- (x0 - 40)..(x0 + 40), z <- (z0 - 40)..(z0 + 40), into: %{}, do: {{x, 63, z}, stone}

    head = Blocks.state("red_bed", %{"facing" => "east", "part" => "head", "occupied" => "false"})
    foot = Blocks.state("red_bed", %{"facing" => "east", "part" => "foot", "occupied" => "false"})
    cells = floor |> Map.put({x0 + 3, 64, z0}, head) |> Map.put({x0 + 2, 64, z0}, foot)
    Valimc.TestDisk.write(base, key, :blocks, cells)
    {:ok, owner} = Valimc.TestWorld.item_owner(key)

    on_exit(fn ->
      :ok = Clock.configure({"minecraft:overworld", :ticks, day})
      :ok = Clock.configure({:difficulty, difficulty, true})

      for k <- scope, {pid, _} <- Valimc.TestWorld.registered(k) do
        try do
          :sys.resume(pid)
          TestScope.kill(pid)
        catch
          :exit, _ -> :ok
        end
      end

      File.rm_rf(base)
    end)

    %{key: key, owner: owner, at: {x0, z0}, base: base}
  end

  defp step(ctx, ticks) do
    {pid, _} = ctx.owner
    TestScope.simulate(pid, ctx.key)
    Region.step({pid, nil}, ticks)
  end

  defp section(ctx), do: Valimc.TestRegion.section(ctx.owner)

  defp raider_ids(ctx, id) do
    for {uuid, entry} <- section(ctx).entities.store.entries,
        body = Valimc.TestBodies.body(entry),
        match?(%Body{}, body),
        Map.get(body.data, :raid) == id,
        do: uuid
  end

  # The group that holds the raid's section now.
  defp group(ctx) do
    {:ok, {pid, _}} = Valimc.TestWorld.owner(ctx.key)
    pid
  end

  # A villager without AI keeps the bed as its home (a claim that never
  # moves or lapses), and a raid starts there at normal difficulty.
  defp village_raid(ctx) do
    {x0, z0} = ctx.at
    :ok = Clock.configure({:difficulty, 2, true})
    :ok = Clock.configure({"minecraft:overworld", :ticks, 1_000})
    {:ok, body} = Body.new("minecraft:villager")
    home = {{:overworld, {x0 + 3, 64, z0}}, :never}
    ai = %{random: 7, memories: %{home: home}}
    body = %{body | mob: %{body.mob | no_ai: true, ai: ai}}
    record = Store.body_record(body, <<31::128>>, {x0 + 0.5, 64.0, z0 + 0.5})
    :ok = Region.drop_items(ctx.owner, [record])

    Valimc.TestWait.until(fn ->
      step(ctx, 1)
      section(ctx).poi_claims != %{}
    end)

    {:ok, raid} = Region.raid_omen(ctx.owner, {x0, 64, z0}, 0)
    raid
  end

  # The section's group again after its process stops (`kill`: a crash).
  defp restart(ctx, how) do
    {pid, _} = ctx.owner

    case how do
      :kill -> TestScope.kill(pid)
      :shutdown -> :ok = DynamicSupervisor.terminate_child(Valimc.RegionSupervisor, pid)
    end

    {:ok, owner} = Valimc.TestWorld.item_owner(ctx.key)
    %{ctx | owner: owner}
  end

  # Every loaded section whose blocks come within 112 of a raid's centre
  # shares the group of the section holding the raid.
  defp assert_reach(ctx) do
    :ok = Regionizer.settle(:overworld)
    groups = Regionizer.groups(:overworld)
    group = group(ctx)
    raids = for {_, s} <- :sys.get_state(group).sections, {_, r} <- s.resource.raids, do: r
    assert raids != []

    for %{center: {cx, _, cz}} <- raids, {pid, keys} <- groups, {sx, sz} = key <- keys do
      dx = max(max(sx * 128 - cx, cx - (sx * 128 + 127)), 0)
      dz = max(max(sz * 128 - cz, cz - (sz * 128 + 127)), 0)

      if dx * dx + dz * dz <= 112 * 112,
        do: assert(pid == group, "#{inspect(key)} is in reach but not in the raid's group")
    end
  end

  defp raiders(ctx, id) do
    for {_, entry} <- section(ctx).entities.store.entries,
        body = Valimc.TestBodies.body(entry),
        match?(%Body{}, body),
        Map.get(body.data, :raid) == id,
        do: body
  end

  test "a raid at a village spawns its first wave and survives a restart", ctx do
    {x0, z0} = ctx.at
    :ok = Clock.configure({:difficulty, 2, true})
    :ok = Clock.configure({"minecraft:overworld", :ticks, 13_000})

    # A villager claims the bed: the village the raid needs.
    {:ok, body} = Body.new("minecraft:villager")
    record = Store.body_record(body, <<31::128>>, {x0 + 0.5, 64.0, z0 + 0.5})
    :ok = Region.drop_items(ctx.owner, [record])

    Valimc.TestWait.until(fn ->
      step(ctx, 10)
      section(ctx).poi_claims != %{}
    end)

    assert {:ok, raid} = Region.raid_omen(ctx.owner, {x0, 64, z0}, 0)
    # The only occupied village POI is the bed's head: the raid's centre.
    assert raid.center == {x0 + 3, 64, z0}
    assert raid.omen_level == 1 and raid.groups == 5 and not raid.started
    assert section(ctx).raids[raid.id] == raid

    # 300 ticks of cooldown, then the first wave.
    step(ctx, 299)
    assert raiders(ctx, raid.id) == []
    kept = section(ctx).raids[raid.id]
    assert kept.active and kept.cooldown == 1 and kept.spawn_pos != nil

    step(ctx, 2)
    kept = section(ctx).raids[raid.id]
    assert kept.groups_spawned == 1
    wave = raiders(ctx, raid.id)
    # Four pillagers, and on normal one bonus pillager or vindicator at most
    # each (`getPotentialBonusSpawns`).
    pillagers = Enum.count(wave, &(&1.type == "minecraft:pillager"))
    assert pillagers in 4..5
    assert (length(wave) - pillagers) in 0..1
    assert Enum.all?(wave, &(&1.data.wave == 1))
    assert Enum.count(wave, & &1.data.patrol_leader) == 1, inspect(Enum.map(wave, & &1.data))
    assert length(kept.members) == length(wave)
    assert kept.total_health > 0

    :ok = Region.flush(elem(ctx.owner, 0))
    TestScope.kill(elem(ctx.owner, 0))
    {:ok, owner} = Valimc.TestWorld.item_owner(ctx.key)
    ctx = %{ctx | owner: owner}

    back = section(ctx).raids[raid.id]
    assert back.groups_spawned == 1 and back.status == :ongoing
    assert back.bar.players == [] and back.spawn_pos == nil
    assert length(raiders(ctx, raid.id)) == length(wave)

    # The raiders relink without adding health.
    step(ctx, 1)
    again = section(ctx).raids[raid.id]
    assert length(again.members) == length(wave)
    assert again.total_health == back.total_health
  end

  # The client's third M4 run (VMC-091): its player left during the countdown,
  # and the section, still loaded but simulating nothing, found no place for
  # the wave and stopped the raid.
  test "a raid nobody holds loaded waits, and goes on when a player is back", ctx do
    raid = village_raid(ctx)
    step(ctx, 200)
    waiting = section(ctx).raids[raid.id]
    assert waiting.active and waiting.groups_spawned == 0

    {pid, _} = ctx.owner
    Region.ticket(pid, ctx.key, :forced, [])
    {:ok, _} = Region.step({pid, nil}, 150)
    away = section(ctx).raids[raid.id]
    refute away.active
    assert {away.status, away.cooldown} == {:ongoing, waiting.cooldown}

    step(ctx, waiting.cooldown + 1)
    assert section(ctx).raids[raid.id].groups_spawned == 1
  end

  test "a raid waiting for its first wave goes on after a restart", ctx do
    raid = village_raid(ctx)
    step(ctx, 100)
    waiting = section(ctx).raids[raid.id]
    assert waiting.groups_spawned == 0 and waiting.active

    ctx = restart(ctx, :shutdown)
    step(ctx, 5)
    back = section(ctx).raids[raid.id]
    assert back.status == :ongoing and back.active
    assert back.cooldown < waiting.cooldown
  end

  test "a raid's counters wait for a checkpoint; its state does not" do
    record = %{
      id: <<1::128>>,
      started: true,
      ticks_active: 10,
      cooldown: 200,
      post_raid: 0,
      total_health: 96.0,
      random: 7,
      celebration: 0,
      spawn_pos: nil,
      groups_spawned: 1,
      bar: %{players: [], name: :raid, progress: 0.5, visible: true}
    }

    ticked = %{
      record
      | ticks_active: 11,
        cooldown: 199,
        random: 8,
        spawn_pos: {1, 64, 2},
        bar: %{record.bar | progress: 0.6}
    }

    assert Raids.counters_only?(record, ticked)
    refute Raids.counters_only?(record, %{ticked | groups_spawned: 2})
    refute Raids.counters_only?(record, %{ticked | bar: %{ticked.bar | players: [<<2::128>>]}})

    loaded =
      Raids.loaded(%{
        record.id => %{
          ticked
          | celebration: 5,
            bar: %{ticked.bar | players: [<<2::128>>], visible: false}
        }
      })

    assert %{celebration: 0, spawn_pos: nil, bar: %{players: [], visible: true}} =
             loaded[record.id]
  end

  # Groups commit every 50 ms in tests; this waits for a commit after now and
  # for its frames to be durable.
  defp committed(ctx) do
    seq = section(ctx).storage.seq
    Process.sleep(120)

    Valimc.TestWait.until(fn ->
      st = section(ctx).storage
      st.outbox == [] and st.in_flight == %{} and st.pending == %{} and st.seq >= seq
    end)
  end

  test "a crash loses the raid's counters since its last checkpoint, not its state", ctx do
    raid = village_raid(ctx)
    step(ctx, 1)
    committed(ctx)
    saved = section(ctx).raids[raid.id]
    step(ctx, 40)
    counted = section(ctx).raids[raid.id]
    assert counted.cooldown == saved.cooldown - 40
    assert Raids.counters_only?(saved, counted)

    # The group's frames left the counters out.
    committed(ctx)
    ctx = restart(ctx, :kill)
    back = section(ctx).raids[raid.id]
    assert {back.cooldown, back.ticks_active} == {saved.cooldown, saved.ticks_active}
    assert back.omen_level == 1 and back.center == raid.center

    # A wave changes its state, which the next frame holds.
    step(ctx, saved.cooldown + 1)

    Valimc.TestWait.until(fn ->
      section(ctx).raids[raid.id].groups_spawned == 1 or step(ctx, 1) == :never
    end)

    spawned = section(ctx).raids[raid.id]
    committed(ctx)
    ctx = restart(ctx, :kill)
    assert section(ctx).raids[raid.id].groups_spawned == 1
    assert length(raiders(ctx, raid.id)) == length(spawned.members)
  end

  test "a raid moves with its section through a merge and a split", ctx do
    raid = village_raid(ctx)
    step(ctx, 301)
    kept = section(ctx).raids[raid.id]
    wave = Enum.sort(raider_ids(ctx, raid.id))
    assert kept.groups_spawned == 1 and wave != []

    # A group four sections east, beyond the merge reach.
    {rx, rz} = ctx.key
    far = {rx + 4, rz}
    {:ok, {other, _}} = Valimc.TestWorld.owner(far)
    :ok = Regionizer.settle(:overworld)
    assert other != group(ctx)

    same = fn ->
      moved = section(ctx).raids[raid.id]

      assert Map.take(moved, [:groups_spawned, :members, :bar, :total_health, :status, :leaders]) ==
               Map.take(kept, [:groups_spawned, :members, :bar, :total_health, :status, :leaders])

      assert Enum.sort(raider_ids(ctx, raid.id)) == wave
    end

    # The merge: the raid's section joins the other group.
    {:ok, [_]} = Region.hand_over(group(ctx), other)
    Valimc.TestWait.until(fn -> group(ctx) == other end)
    assert Enum.sort(Region.sections(other)) == Enum.sort([ctx.key, far])
    same.()

    # The split: it leaves in a new group of its own.
    {:ok, split, [_]} = Region.split(other, :overworld, [ctx.key])
    on_exit(fn -> if Process.alive?(split), do: TestScope.kill(split) end)
    Valimc.TestWait.until(fn -> group(ctx) == split end)
    assert Region.sections(split) == [ctx.key]
    same.()

    # It ticks on there without counting its raiders' health again.
    TestScope.simulate(split, ctx.key)
    Region.step({split, nil}, 1)
    again = section(ctx).raids[raid.id]
    assert again.groups_spawned == 1 and again.total_health == kept.total_health
    assert length(again.members) == length(kept.members)
  end

  test "every loaded section in a raid's reach is in its group after each regionizer change",
       ctx do
    _raid = village_raid(ctx)
    {rx, rz} = ctx.key
    assert_reach(ctx)

    # Loads merge groups: a neighbour, one beyond the raid's reach, the
    # sections that join it, and a diagonal neighbour.
    for key <- [{rx + 1, rz}, {rx + 4, rz}, {rx + 3, rz}, {rx + 2, rz}, {rx - 1, rz - 1}] do
      {:ok, _} = Valimc.TestWorld.owner(key)
      assert_reach(ctx)
    end

    # The regionizer splits only pieces that are not beside each other; a
    # piece beyond the raid's reach leaves, and the reach stays.
    {:ok, _, [_]} = Region.split(group(ctx), :overworld, [{rx + 4, rz}])
    assert_reach(ctx)
  end

  test "a bar shown to a player who left the group is removed from that player", ctx do
    raid = village_raid(ctx)
    step(ctx, 1)
    # A player the bar was shown to, now hosted by this test process.
    gone = <<0x70::8, 7::120>>
    {:ok, _} = Registry.register(Valimc.PlayerRegistry, gone, :hosted)
    {pid, _} = ctx.owner

    :sys.replace_state(pid, fn state ->
      key = Enum.find(Map.keys(state.sections), &(state.sections[&1].resource.raids != %{}))

      update_in(state.sections[key].resource.raids[raid.id].bar.players, &[gone | &1])
    end)

    # The raid's next player update (every 20 ticks) drops the player.
    step(ctx, 21)
    removal = Valimc.Protocol.BossPackets.remove(raid.id)
    assert_receive {:player, ^gone, {:boss_packet, ^removal}}, 5_000
    assert section(ctx).raids[raid.id].bar.players == []
  end

  # The M4 gate's persistence (VMC-084 item 3): what a crash without a
  # checkpoint loses is above; a checkpoint and a clean shutdown lose none
  # of a raid in progress, its counters included.
  test "a crash after a checkpoint and a clean shutdown keep a raid's counters", ctx do
    raid = village_raid(ctx)
    step(ctx, 301)

    # Raiders by uuid: a load gives them fresh entity ids.
    uuids = fn ctx ->
      ids = MapSet.new(raider_ids(ctx, raid.id))
      store = section(ctx).entities.store
      Enum.sort(for {uuid, id} <- store.uuids, id in ids, do: uuid)
    end

    wave = uuids.(ctx)
    assert wave != []

    # As the next load sees a record (`Raids.loaded/1`), raiders and all.
    same = fn ctx, saved ->
      back = section(ctx).raids[raid.id]
      assert back == Raids.loaded(%{raid.id => saved})[raid.id]
      assert uuids.(ctx) == wave
    end

    # Counters moved since the wave's frame; a checkpoint takes them.
    step(ctx, 25)
    saved = section(ctx).raids[raid.id]
    assert saved.groups_spawned == 1 and saved.members != [] and saved.total_health > 0
    {pid, epoch} = ctx.owner
    :ok = Region.flush(pid)
    send(pid, {:resource, epoch, {:save, :force}})

    Valimc.TestWait.until(fn ->
      st = section(ctx).storage
      st.checkpointing == nil and st.checkpoint_seq == st.seq
    end)

    ctx = restart(ctx, :kill)
    same.(ctx, saved)

    # A clean shutdown saves the counters it has without being asked.
    step(ctx, 15)
    saved = section(ctx).raids[raid.id]
    ctx = restart(ctx, :shutdown)
    same.(ctx, saved)
  end

  # VMC-044e7: the raid bench's owner crashed on a vindicator's first crack
  # in a door, which named the whole entity where its id belongs.
  test "a mob's crack in a block names the mob by its entity id" do
    entity = %{entity_id: 757, uuid: <<1::128>>, x: 14.6, y: 64.0, z: 13.3}
    store = %{entries: %{3 => %{entity: entity}}}

    steps = [
      %{
        id: 3,
        effects: [{:destroy_progress, {14, 64, 12}, 0}, {:level_event, {14, 64, 12}, 1019, 0}]
      }
    ]

    # The packet takes it (the entity map made it raise).
    assert [{757, cell, stage}] = Valimc.World.Section.Mobs.mob_cracks(steps, store)
    assert {cell, stage} == {{14, 64, 12}, 0}
    id = Valimc.Protocol.Data.id(:play, :clientbound, "block_destruction")
    assert {^id, _} = Valimc.Protocol.Packets.block_destruction(757, cell, stage)
  end

  test "a dimension type whose can_start_raid is false starts no raid" do
    starts? = &Raids.world(&1, []).can_start_raid?.({0, 64, 0})
    assert starts?.(:overworld) and starts?.(:the_end)
    refute starts?.(:the_nether)

    world = %{
      can_start_raid?: fn _ -> false end,
      read: fn _ -> 0 end,
      find: fn _, _ -> [] end,
      pois: %{}
    }

    assert Raids.create_or_extend(world, [], {0, 64, 0}, 0, 2) == :none
  end

  test "the bar's titles" do
    assert {:compound, %{"translate" => {:string, "event.minecraft.raid"}}} = Raids.title(:raid)

    assert {:compound, %{"extra" => _}} = Raids.title({:remaining, 2})
  end
end
