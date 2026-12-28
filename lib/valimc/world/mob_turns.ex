defmodule Valimc.World.MobTurns do
  @moduledoc """
  The native mob turns of a group's sections, side by side where they touch
  none of the same mobs (VMC-057b, VMC-100).

  A section's mobs reach into the sections beside it, so two sections at
  least three apart share nothing but what their ticks leave for each other
  (`mob_tick.rs`), and any two closer take their turns one after the other.
  `order/1` puts a group's sections in one order; `run/1` hands them to one
  native call, whose threads start each section's turns as soon as those
  before it that it is close to are done (`mob_turns.rs`). The turns do what
  they would do one section after another in that order, however many run at
  once.

  The group waits for what they did, so its sections stay its own, and a turn that
  fails fails the group as it would in it. Until then its process is free for what
  concerns neither mobs nor blocks: `meanwhile`.
  """
  alias Valimc.Entity.MobTicks
  alias Valimc.Native

  # Fewer mobs than this in every section turn here, on a normal scheduler.
  @worth 4

  @type key :: {integer, integer}
  @type call :: %{
          native: term,
          source: term,
          tick: integer,
          mask: non_neg_integer,
          random: integer,
          extra: map,
          alone: boolean
        }

  @doc "The sections of `calls` (`[{key, call}]`) in the order of their turns."
  @spec order([{key, term}]) :: [{key, term}]
  def order(calls) do
    Enum.sort_by(calls, fn {{x, z}, _} -> {Integer.mod(x, 3), Integer.mod(z, 3), x, z} end)
  end

  @doc """
  What the turns of `calls` (`[{key, call}]`) did, by key. Where several threads take
  them, `meanwhile` runs here, told how many mobs turn.
  """
  @spec run([{key, call}], (non_neg_integer -> term)) :: %{key => term}
  def run(calls, meanwhile \\ fn _mobs -> :ok end) do
    calls = order(calls)
    if together?(calls), do: side_by_side(calls, meanwhile), else: Map.new(calls, &turn/1)
  end

  @doc "One section's turns."
  def take(%{native: native, source: source, tick: tick, mask: mask} = call),
    do: MobTicks.native_tick(native, source, tick, mask, call.random, call.extra)

  defp turn({key, call}), do: {key, take(call)}

  defp together?([_, _ | _] = calls) do
    # A dragon's turn reads the mobs of every section.
    Enum.any?(calls, &(weight(&1) >= @worth)) and
      not Enum.any?(calls, fn {_, call} -> call.alone end)
  end

  defp together?(_), do: false

  defp side_by_side([{_, %{source: {:world, world}, tick: tick}} | _] = calls, meanwhile) do
    given =
      for {key, call} = turn <- calls,
          do: {key, call.native.ref, call.mask, call.random, call.extra, weight(turn)}

    running = Native.mob_sections_start(world, tick, given)
    given |> Enum.map(&elem(&1, 5)) |> Enum.sum() |> meanwhile.()
    did = Native.mob_sections_done(running)
    Enum.zip_with(calls, did, fn {key, _}, did -> {key, MobTicks.report(did)} end) |> Map.new()
  end

  defp weight({_, call}), do: Map.get(call.extra, :units, 16)
end
