defmodule Valimc.World.MobTurns do
  @moduledoc """
  The native mob turns of a group's sections, side by side where they touch
  none of the same mobs (VMC-057b, VMC-100).

  A section's mobs reach into the sections beside it, so two sections at
  least three apart share nothing but what their ticks leave for each other
  (`mob_tick.rs`), and any two closer take their turns one after the other.
  `order/1` puts a group's sections in one order, those three apart next to
  each other; `run/1` starts each section's turns as soon as those before it
  that it is close to are done. The turns do what they would do one section
  after another in that order, however many run at once.

  The turns run in processes that live for the call and own nothing: the
  group waits for them, so its sections stay its own, and a turn that fails
  fails the group as it would in it.
  """
  # Erlang loses messages otherwise (docs/architecture.md, Processes that wait).
  @compile :no_recv_opt
  alias Valimc.Entity.MobTicks

  # Fewer mobs than this take their turns in less time than a process for
  # them costs.
  @worth 4
  # A group this far behind has no cores to spare, and would look through
  # its mailbox for each result.
  @behind 200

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

  @doc "Whether the turns of two sections may touch the same mobs."
  def close?({x, z}, {u, v}), do: abs(x - u) < 3 and abs(z - v) < 3

  @doc "What the turns of `calls` (`[{key, call}]`) did, by key."
  @spec run([{key, call}]) :: %{key => term}
  def run(calls) do
    calls = order(calls)
    if together?(calls), do: side_by_side(calls), else: Map.new(calls, &turn/1)
  end

  @doc "One section's turns."
  def take(%{native: native, source: source, tick: tick, mask: mask} = call),
    do: MobTicks.native_tick(native, source, tick, mask, call.random, call.extra)

  defp turn({key, call}), do: {key, take(call)}

  defp together?([_, _ | _] = calls) do
    # A dragon's turn reads the mobs of every section.
    Enum.count(calls, &(weight(&1) >= @worth)) > 1 and
      not Enum.any?(calls, fn {_, call} -> call.alone end) and
      :erlang.system_info(:schedulers_online) > 1 and
      match?({_, n} when n < @behind, Process.info(self(), :message_queue_len))
  end

  defp together?(_), do: false

  # `waits`: how many turns each section waits for; `then`: the sections that
  # wait for each.
  defp side_by_side(calls) do
    {waits, next, _} =
      Enum.reduce(calls, {%{}, %{}, %{}}, fn {{x, z} = key, _} = call, {waits, next, before} ->
        near =
          for dx <- -2..2, dz <- -2..2, is_map_key(before, {x + dx, z + dz}), do: {x + dx, z + dz}

        next = Enum.reduce(near, next, &Map.update(&2, &1, [call], fn all -> [call | all] end))
        {Map.put(waits, key, length(near)), next, Map.put(before, key, true)}
      end)

    ready = Enum.filter(calls, fn {key, _} -> waits[key] == 0 end)
    advance(ready, %{}, %{waits: waits, next: next, did: %{}})
  end

  # Every section of `ready` starts, those with few mobs here and now, and
  # then the group waits for one of `running`.
  defp advance([{key, _} = call | ready], running, acc) do
    if weight(call) >= @worth do
      {_, ref} = spawn_monitor(fn -> exit({:turned, take(elem(call, 1))}) end)
      advance(ready, Map.put(running, ref, key), acc)
    else
      done(key, take(elem(call, 1)), ready, running, acc)
    end
  end

  defp advance([], running, acc) when running == %{}, do: acc.did

  defp advance([], running, acc) do
    receive do
      {:DOWN, ref, :process, _, reason} when is_map_key(running, ref) ->
        {key, running} = Map.pop!(running, ref)

        case reason do
          {:turned, did} -> done(key, did, [], running, acc)
          reason -> exit(reason)
        end
    end
  end

  defp done(key, did, ready, running, acc) do
    {ready, waits} =
      Enum.reduce(Map.get(acc.next, key, []), {ready, acc.waits}, fn {k, _} = call,
                                                                     {ready, waits} ->
        case waits do
          %{^k => 1} -> {[call | ready], waits}
          %{^k => n} -> {ready, %{waits | k => n - 1}}
        end
      end)

    advance(ready, running, %{acc | waits: waits, did: Map.put(acc.did, key, did)})
  end

  defp weight({_, call}), do: Map.get(call.extra, :units, 16)
end
