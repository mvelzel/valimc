defmodule Valimc.FootstepsTest do
  @moduledoc "What moving sounds like (VMC-051e, `Entity.applyMovementEmissionAndPlaySound`)."
  use ExUnit.Case, async: true
  alias Valimc.Data.{Blocks, GameEvents}
  alias Valimc.World.Footsteps

  @stone Blocks.default_state("stone")
  @move %{ground: true, block: @stone, wet: false}

  # The events of `moves` (each what differs from walking on stone), tick by tick.
  defp walk(moves) do
    {heard, _} =
      Enum.map_reduce(moves, Footsteps.new({0.0, 64.0, 0.0}, false), fn move, strides ->
        {strides, events} = Footsteps.stride(strides, Map.merge(@move, move))
        {events, strides}
      end)

    heard
  end

  test "a step every block and two thirds, with the block it is on" do
    heard = walk(for n <- 1..20, do: %{to: {n * 0.25, 64.0, 0.0}})
    assert Enum.uniq(List.flatten(heard)) == [{:step, @stone}]
    # 0.6 of the way counts: past 1, then past every whole number.
    assert for({[_], n} <- Enum.with_index(heard, 1), do: n) == [7, 14, 20]
  end

  test "no step in the air, swimming nor told to be quiet" do
    far = for n <- 1..10, do: %{to: {n * 0.5, 64.0, 0.0}}

    assert walk(for m <- far, do: Map.merge(m, %{ground: false, block: nil})) |> List.flatten() ==
             []

    assert walk(for m <- far, do: Map.put(m, :quiet, true)) |> List.flatten() == []

    assert [:splash | strokes] =
             for(
               {event, nil} <-
                 List.flatten(walk(for m <- far, do: Map.merge(m, %{wet: true, swimming: true}))),
               do: event
             )

    assert strokes != [] and Enum.uniq(strokes) == [:swim]
  end

  test "a fall ends in a landing on its block, and one into water in a splash" do
    down = [%{to: {0.0, 63.5, 0.0}, ground: false, block: nil}]
    assert walk(down ++ [%{to: {0.0, 63.0, 0.0}}]) == [[], [{:hit_ground, @stone}]]

    assert walk(down ++ [%{to: {0.0, 63.0, 0.0}, ground: false, block: nil, wet: true}]) ==
             [[], [{:splash, nil}]]
  end

  test "a minecart on rails steps without ground and does not land" do
    rail = Blocks.default_state("rail")

    ride =
      for n <- 1..10, do: %{to: {n * 0.4, 64 - n * 0.4, 0.0}, ground: n == 10, rails: true}

    heard = walk(for m <- ride, do: Map.merge(m, %{ground: false, block: rail}))
    assert Enum.uniq(List.flatten(heard)) == [{:step, rail}]
    assert {:hit_ground, @stone} not in List.flatten(walk(ride))
  end

  test "wings beat by the tick or by the way flown" do
    air = %{ground: false, block: nil}
    assert walk([Map.merge(air, %{to: {0.1, 64.0, 0.0}, beats: true})]) == [[{:flap, nil}]]

    flown =
      walk(for n <- 1..10, do: Map.merge(air, %{to: {n * 0.5, 64.0, 0.0}, beats: 0.5}))

    assert length(List.flatten(flown)) in 2..5
  end

  test "what is put elsewhere made no steps on the way" do
    assert walk([%{to: {100.0, 64.0, 0.0}}, %{to: {100.1, 64.0, 0.0}}]) == [[], []]
  end

  test "every event the server raises is one of vanilla's" do
    known = MapSet.new(GameEvents.names())

    raised =
      for path <- Path.wildcard("lib/valimc/**/*.ex"),
          source = File.read!(path),
          pattern <- [
            ~r/GameEvents\.emit(?:_at)?\(\s*:(\w+)/,
            ~r/Noise\.(?:make|make_at|make_near|use_item)\([^,()]+,\s*:(\w+)/,
            ~r/Noise\.(?:make|make_at|make_near|use_item)\([^,()]+,[^,()]+,\s*:(\w+)/
          ],
          [_, name] <- Regex.scan(pattern, source),
          uniq: true,
          do: {Path.basename(path), name}

    assert length(raised) > 40
    assert for({path, name} <- raised, String.to_atom(name) not in known, do: {path, name}) == []

    # What blocks raise as they change.
    noises =
      for id <- 0..(Blocks.block_count() - 1),
          states = Enum.take(Blocks.states(Blocks.name(id)), 40),
          a <- states,
          b <- states,
          event = Valimc.Blocks.Noises.of(a, b, true),
          uniq: true,
          do: event

    assert :block_open in noises and :block_activate in noises
    assert Enum.reject(noises, &(&1 in known)) == []
  end
end
