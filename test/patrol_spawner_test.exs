defmodule Valimc.PatrolSpawnerTest do
  @moduledoc """
  The patrol spawner's tick (VMC-044d6) beside its oracle stage (`patrols`):
  it waits ten to eleven minutes between tries, does nothing without
  monsters or its rule, and no patrol comes before the early game ends, to
  a spectator or near a village.
  """
  use ExUnit.Case, async: true
  alias Valimc.Data.JavaRandom
  alias Valimc.World.PatrolSpawner

  # A seed whose first tick reaches the spot (its `nextInt(5)` is 0).
  defp context(overrides \\ %{}) do
    Map.merge(
      %{
        enemies: true,
        rule: true,
        players: [{8.5, 65.0, 8.5, false, false}],
        darken: 0,
        allowed?: fn _ -> true end,
        difficulty: fn _ -> Valimc.Living.LocalDifficulty.new(:normal, 200_000, 0, 1.0) end,
        village?: fn _ -> false end,
        place: fn spot, size, random -> {List.duplicate(spot, size), random} end
      },
      overrides
    )
  end

  defp reaching do
    Enum.find_value(1..200, fn seed ->
      random = JavaRandom.new(seed)
      {_, after_timer} = JavaRandom.next_int(random, 1200)
      if match?({0, _}, JavaRandom.next_int(after_timer, 5)), do: random
    end)
  end

  test "it counts down, then waits ten to eleven minutes" do
    random = JavaRandom.new(3)
    assert {4, ^random, []} = PatrolSpawner.decide(5, random, context())
    {countdown, _, _} = PatrolSpawner.decide(1, random, context())
    assert countdown in 12_000..13_199
  end

  test "nothing without monsters or its rule: the countdown holds" do
    random = JavaRandom.new(3)
    assert {1, ^random, []} = PatrolSpawner.decide(1, random, context(%{enemies: false}))
    assert {1, ^random, []} = PatrolSpawner.decide(1, random, context(%{rule: false}))
  end

  test "a patrol of ceil(local difficulty) + 1 comes 24 to 47 blocks off" do
    {_, _, members} = PatrolSpawner.decide(1, reaching(), context())
    assert [{x, 65, z} | _] = members
    assert abs(x - 8) in 24..47 and abs(z - 8) in 24..47
    # Normal, day 9: an effective difficulty a little over 1.5.
    assert length(members) == 3
  end

  test "no patrol before the early game ends, to a spectator or near a village" do
    random = reaching()
    assert {_, _, []} = PatrolSpawner.decide(1, random, context(%{allowed?: fn _ -> false end}))
    spectator = %{players: [{8.5, 65.0, 8.5, true, false}]}
    assert {_, _, []} = PatrolSpawner.decide(1, random, context(spectator))
    assert {_, _, []} = PatrolSpawner.decide(1, random, context(%{village?: fn _ -> true end}))
    assert {_, _, []} = PatrolSpawner.decide(1, random, context(%{darken: 4}))
  end

  test "patrols come from the overworld clock's 120000th tick on, not in mushroom fields" do
    fields = Valimc.Data.Registries.id("minecraft:worldgen/biome", "minecraft:mushroom_fields")

    comes = fn ticks, biome ->
      moment = %{clocks: %{"minecraft:overworld" => ticks}, rain: 0.0, thunder: 0.0}
      name = "minecraft:gameplay/can_pillager_patrol_spawn"
      Valimc.World.Attributes.value_in("minecraft:overworld", name, biome, moment)
    end

    refute comes.(119_999, nil)
    assert comes.(120_000, nil) and comes.(10_000_000, nil)
    refute comes.(120_000, fields)
  end
end
