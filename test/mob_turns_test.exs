defmodule Valimc.MobTurnsTest do
  @moduledoc """
  VMC-057b: the mob turns of sections that touch none of the same mobs, side
  by side as one after another.
  """
  use ExUnit.Case, async: true
  alias Valimc.Entity.{Body, NativeMobs, Store}
  alias Valimc.Native
  alias Valimc.World.{Blocks, MobTurns}
  alias Valimc.World.Section.Shots

  test "the order is one, and names sections that can run at once one after another" do
    calls = for x <- -5..5, z <- -4..6, do: {{x, z}, nil}
    order = MobTurns.order(Enum.shuffle(calls))
    assert order == MobTurns.order(calls)
    assert Enum.sort(order) == Enum.sort(calls)

    for [{{x, z}, _}, {{u, v}, _}] <- order |> Enum.take(12) |> Enum.chunk_every(2),
        do: assert(abs(x - u) > 2 or abs(z - v) > 2)
  end

  # Sections beside each other, whose mobs are guests in each other's turns,
  # and others that share nothing.
  @keys [{0, 0}, {1, 0}, {3, 0}, {4, 0}, {6, 0}]

  test "turns side by side do what they do one after another" do
    Valimc.Entity.MobFacts.install!()

    alone =
      play(fn calls ->
        for {key, call} <- MobTurns.order(calls), into: %{}, do: {key, MobTurns.take(call)}
      end)

    assert play(&MobTurns.run/1) == alone
    # They moved.
    assert Enum.count(alone, fn {_, _, {from, to}} -> from != to end) > 20
  end

  test "the group's process is told how many mobs turn, and free until they did" do
    Valimc.Entity.MobFacts.install!()
    {world, natives} = group()
    calls = for key <- @keys, do: {key, call(world, natives[key], 1, 77)}
    test = self()
    did = MobTurns.run(calls, &send(test, {:meanwhile, &1}))
    assert_received {:meanwhile, 40}
    assert did |> Map.keys() |> Enum.sort() == Enum.sort(@keys)

    # One section's turns are the process's own.
    MobTurns.run(Enum.take(calls, 1), &send(test, {:meanwhile, &1}))
    refute_received {:meanwhile, _}
  end

  test "a turn that fails fails its group" do
    Valimc.Entity.MobFacts.install!()
    {world, natives} = group()
    call = call(world, natives[{0, 0}], 1, 1)
    broken = %{call | native: natives[{3, 0}], extra: %{units: 8, items: :none}}
    calls = [{{0, 0}, call}, {{3, 0}, broken}, {{6, 0}, broken}]

    assert_raise ArgumentError, fn -> MobTurns.run(calls) end
  end

  test "a section is ticked only over the world of its owner" do
    Valimc.Entity.MobFacts.install!()
    {world, _} = group()
    other = Task.async(fn -> elem(group(), 1)[{0, 0}] end) |> Task.await()
    assert_raise MatchError, ~r/not_owner/, fn -> MobTurns.take(call(world, other, 1, 1)) end
  end

  # `Mob.disableLookControlThisTick`, after `/rotate`.
  test "a mob that a command turned keeps its look for a tick" do
    Valimc.Entity.MobFacts.install!()
    {world, natives} = group()
    native = natives[{0, 0}]

    for id <- ids({0, 0}) do
      {at, row, _, _} = Native.mob_section_body(native.ref, id)
      stance = {at, {90.0, 40.0, 90.0}, row.velocity, row.on_ground}
      {:ok, _} = Native.mob_section_sync(native.ref, id, stance, 0)
      if rem(id, 2) == 0, do: {:ok, _} = Native.mob_section_effect(native.ref, id, {:turned})
    end

    kept = fn tick ->
      level(world, tick)
      MobTurns.take(call(world, native, tick, 77))

      for id <- ids({0, 0}),
          {_, row, _, _} = Native.mob_section_body(native.ref, id),
          {row.pitch, row.head_yaw} == {40.0, 90.0},
          do: id
    end

    assert kept.(1) == Enum.filter(ids({0, 0}), &(rem(&1, 2) == 0))
    assert kept.(2) == []
  end

  defp play(run) do
    {world, natives} = group()
    from = bodies(natives)

    for tick <- 1..60, reduce: Map.new(@keys, &{&1, 77}) do
      randoms ->
        level(world, tick)
        did = run.(for key <- @keys, do: {key, call(world, natives[key], tick, randoms[key])})
        Map.merge(randoms, Map.new(did, fn {key, {random, _}} -> {key, random} end))
    end

    for {{key, id, at}, {key, id, to}} <- Enum.zip(from, bodies(natives)), do: {key, id, {at, to}}
  end

  defp bodies(natives) do
    for key <- @keys, id <- ids(key) do
      {at, row, _, _} = Native.mob_section_body(natives[key].ref, id)
      {key, id, {at, row.velocity, row.yaw}}
    end
  end

  defp ids(key), do: for(n <- 1..8, do: Enum.find_index(@keys, &(&1 == key)) * 8 + n)

  defp group do
    world = Native.mob_world_new()

    sections =
      for {sx, sz} = key <- @keys do
        native = NativeMobs.new(key)
        {:ok, blocks} = Blocks.new(key)
        chunks = for x <- 0..7, z <- 0..7, do: {{sx * 8 + x, sz * 8 + z}, nil}
        Blocks.snapshots(blocks, chunks, 1)

        mobs =
          for id <- ids(key) do
            {:ok, body} = Body.new("minecraft:cow")
            # Close to the next section's edge, where they push its mobs.
            at = {sx * 128 + 127.2 - rem(id, 4) * 0.9, 64.0, sz * 128 + 60.5 + rem(id, 3) * 0.8}
            {id, Store.body_record(body, <<id::128>>, at)}
          end

        {:ok, _} = NativeMobs.insert(native, mobs, true)
        {key, blocks, native}
      end

    Native.mob_world_set(world, %{
      sections: for({{x, z}, blocks, native} <- sections, do: {x, z, blocks.ref, native.ref}),
      players: [],
      loot: Valimc.Blocks.Loot.registry()
    })

    level(world, 0)
    {world, Map.new(sections, fn {key, _, native} -> {key, native} end)}
  end

  defp level(world, tick) do
    level = Shots.native_level(:overworld, tick)
    rest = %{away: [], asked: [], abroad: [], ears: [{0.0, 64.0, 0.0}], open: []}
    Native.mob_world_set(world, %{level: Map.merge(level, rest)})
  end

  defp call(world, native, tick, random) do
    %{
      native: native,
      source: {:world, world},
      tick: tick,
      mask: 0xFFFF_FFFF_FFFF_FFFF,
      random: random,
      extra: %{units: 8, items: []},
      alone: false
    }
  end
end
