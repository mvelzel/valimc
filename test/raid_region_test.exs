defmodule Valimc.RaidRegionTest do
  @moduledoc """
  A raid in its group (VMC-044e1): made at a village by an omen, kept by its
  centre's section, its first wave spawned after the 300-tick cooldown as
  raiders of the raid (one of them its captain), and the raid and its
  raiders back after a restart, the raid without the parts vanilla does not
  save.
  """
  use ExUnit.Case, async: false
  alias Valimc.Data.Blocks
  alias Valimc.Entity.{Body, Store}
  alias Valimc.TestScope
  alias Valimc.World.{Clock, Raids, Region}

  setup do
    nonce = System.unique_integer([:positive])
    key = {71_000 + rem(nonce, 333) * 3, 2903}
    base = Path.join(System.tmp_dir!(), "valimc-raid-#{nonce}")
    day = Clock.snapshot().clocks["minecraft:overworld"].total_ticks
    difficulty = elem(Clock.difficulty(), 0).level

    TestScope.isolate(TestScope.neighborhood(key),
      world_path: base,
      item_simulation: true,
      region_ticks: :manual
    )

    File.mkdir_p!(base)
    Valimc.TestDisk.write(base, key, :items, %{records: []})
    {rx, rz} = key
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

  defp step(ctx, ticks) do
    {pid, _} = ctx.owner
    TestScope.simulate(pid, ctx.key)
    Region.step({pid, nil}, ticks)
  end

  defp section(ctx), do: Valimc.TestRegion.section(ctx.owner)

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

  test "the bar's titles" do
    assert {:compound, %{"translate" => {:string, "event.minecraft.raid"}}} = Raids.title(:raid)

    assert {:compound, %{"extra" => _}} = Raids.title({:remaining, 2})
  end
end
