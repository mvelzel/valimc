defmodule Valimc.RaidVillagersRegionTest do
  @moduledoc """
  What villagers in a raid hand their owner (VMC-044e6, tested in VMC-044e7):
  a villager gathering before the first wave rings the bell, which the
  owner rings through the bell's own rules (its block event, its shaking
  block entity); after a won raid celebrating villagers fire rockets, which
  the owner makes from their eyes with the celebration's item. The gifts a
  villager throws to a hero need a player, so `Valimc.RaidFlowTest` checks
  them. Which villager rings, fires or throws when is `check_village.exs`'.
  """
  use ExUnit.Case, async: false
  # Not async: it changes the world clock and the difficulty.
  alias Valimc.Data.{Blocks, EffectTypes}
  alias Valimc.Entity.{Body, FireworkRocket, Store}
  alias Valimc.TestScope
  alias Valimc.World.{Clock, Region}

  setup do
    nonce = System.unique_integer([:positive])
    key = {77_000 + rem(nonce, 111) * 9, 2917}
    base = Path.join(System.tmp_dir!(), "valimc-raid-villagers-#{nonce}")
    day = Clock.snapshot().clocks["minecraft:overworld"].total_ticks
    difficulty = elem(Clock.difficulty(), 0).level
    scope = TestScope.neighborhood(key)

    TestScope.isolate(scope, world_path: base, item_simulation: true, region_ticks: :manual)

    File.mkdir_p!(base)
    Valimc.TestDisk.write(base, key, :items, %{records: []})
    {rx, rz} = key
    {x0, z0} = {rx * 128 + 64, rz * 128 + 64}
    stone = Blocks.default_state("stone")

    floor =
      for x <- (x0 - 40)..(x0 + 40), z <- (z0 - 40)..(z0 + 40), into: %{}, do: {{x, 63, z}, stone}

    bed = fn {x, z} ->
      [
        {{x + 1, 64, z},
         Blocks.state("red_bed", %{"facing" => "east", "part" => "head", "occupied" => "false"})},
        {{x, 64, z},
         Blocks.state("red_bed", %{"facing" => "east", "part" => "foot", "occupied" => "false"})}
      ]
    end

    bell = {x0, 64, z0 - 3}

    cells =
      floor
      |> Map.merge(Map.new(bed.({x0 + 6, z0 + 2}) ++ bed.({x0 - 7, z0 - 5})))
      |> Map.put(bell, Blocks.state("bell", %{"attachment" => "floor", "facing" => "north"}))

    Valimc.TestDisk.write(base, key, :blocks, cells)
    :ok = Clock.configure({"minecraft:overworld", :ticks, 1_000})
    :ok = Clock.configure({"minecraft:overworld", :paused, true})
    {:ok, owner} = Valimc.TestWorld.item_owner(key)

    on_exit(fn ->
      :ok = Clock.configure({"minecraft:overworld", :paused, false})
      :ok = Clock.configure({"minecraft:overworld", :ticks, day})
      :ok = Clock.configure({:difficulty, difficulty, true})

      for k <- scope, {pid, _} <- Valimc.TestWorld.registered(k) do
        try do
          TestScope.kill(pid)
        catch
          :exit, _ -> :ok
        end
      end

      File.rm_rf(base)
    end)

    %{
      key: key,
      owner: owner,
      at: {x0, z0},
      bell: bell,
      homes: [{x0 + 7, 64, z0 + 2}, {x0 - 6, 64, z0 - 5}]
    }
  end

  defp group(ctx) do
    {:ok, {pid, _}} = Valimc.TestWorld.owner(ctx.key)
    pid
  end

  defp step(ctx, ticks) do
    pid = group(ctx)
    TestScope.simulate(pid, ctx.key)
    {:ok, _} = Region.step({pid, nil}, ticks)
  end

  defp sections(ctx), do: Map.values(:sys.get_state(group(ctx), 30_000).sections)

  defp raid(ctx) do
    Enum.find_value(sections(ctx), fn s -> s.resource.raids |> Map.values() |> List.first() end)
  end

  # Two villagers with their beds as homes and the bell as their meeting
  # point (claims that never lapse), kept alive by Resistance V; a raid at
  # the village after they claim them.
  defp village(ctx, difficulty) do
    {x0, z0} = ctx.at
    :ok = Clock.configure({:difficulty, difficulty, true})

    uuids =
      for {home, n} <- Enum.with_index(ctx.homes, 1) do
        {:ok, body} = Body.new("minecraft:villager")

        memories = %{
          home: {{:overworld, home}, :never},
          meeting_point: {{:overworld, ctx.bell}, :never}
        }

        body = %{body | mob: %{body.mob | ai: %{random: 7 + n, memories: memories}}}
        uuid = <<0x51, n::120>>
        record = Store.body_record(body, uuid, {x0 + n - 0.5, 64.0, z0 + 0.5})
        :ok = Region.drop_items(ctx.owner, [record])
        uuid
      end

    resistance = EffectTypes.id("resistance")

    assert {:ok, [_, _]} =
             Region.effect_entities(
               ctx.owner,
               uuids,
               {:add, resistance, {1_000_000, 4, false, false, true}}
             )

    Valimc.TestWait.until(fn ->
      step(ctx, 1)
      map_size(Valimc.TestRegion.section(ctx.owner).poi_claims) >= 3
    end)

    {:ok, raid} = Region.raid_omen(ctx.owner, {x0, 64, z0}, 0)
    {uuids, raid}
  end

  # Steps one tick at a time until `fun` holds, at most `limit` ticks.
  defp step_until(ctx, limit, fun) do
    Enum.find_value(1..limit, fn _ ->
      step(ctx, 1)
      fun.()
    end)
  end

  test "a villager gathering before the first wave rings the bell", ctx do
    {_, raid} = village(ctx, 2)
    assert raid.groups_spawned == 0

    # The ring is the bell's block event: its block entity shakes.
    rung =
      step_until(ctx, 1_200, fn ->
        case Valimc.TestRegion.section(ctx.owner).bells[ctx.bell] do
          {_, _, true, _, _, _} = bell -> bell
          _ -> nil
        end
      end)

    assert rung, "no villager rang the bell"
    # Only villagers ring here; the raid had not spawned a wave when they did.
    assert raid(ctx).groups_spawned <= 1
  end

  test "after a won raid celebrating villagers fire rockets from their eyes", ctx do
    # Easy: three waves, each killed once it spawned.
    {villagers, raid} = village(ctx, 1)

    won =
      step_until(ctx, 3_000, fn ->
        current = raid(ctx)

        if current.members != [] do
          uuids = Enum.map(current.members, &elem(&1, 0))

          for s <- sections(ctx),
              do: {:ok, _} = Region.kill_entities({group(ctx), s.resource.epoch}, uuids)
        end

        current.status == :victory and current
      end)

    assert %{id: id, groups_spawned: 3} = won
    assert id == raid.id

    # A rocket lives 18 to 34 ticks: look at every tick of the celebration.
    rocket =
      step_until(ctx, 600, fn ->
        Enum.find_value(sections(ctx), fn s ->
          Enum.find_value(s.resource.entities.store.entries, fn {_, entry} ->
            if match?(%{body: %{type: "minecraft:firework_rocket"}}, entry),
              do: entry
          end)
        end)
      end)

    assert rocket, "no villager fired a rocket"
    assert rocket.body.data.owner.uuid in villagers

    assert [%{"shape" => "burst", "colors" => [colour]}] =
             FireworkRocket.explosions(rocket.body.data.item)

    assert colour in FireworkRocket.colours()
    assert FireworkRocket.flight(rocket.body.data.item) in 0..2
  end
end
