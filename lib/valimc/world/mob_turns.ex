defmodule Valimc.World.MobTurns do
  @moduledoc """
  The native mob turns of a group's sections, side by side where they touch
  none of the same mobs (VMC-057b).

  A section's mobs reach into the sections beside it, so two sections at
  least three apart share nothing but what their ticks leave for each other
  (`mob_tick.rs`). `apart/1` sorts a group's sections into classes of such
  sections. The group ticks a class together: it brings each up to its
  mobs' turns, `run/1` takes the turns, and what they did applies in the
  group, one section after another.

  The turns run in processes that live for the call and own nothing: the
  group waits for them, so its sections stay its own, and a turn that fails
  fails the group as it would in it.
  """
  @compile :no_recv_opt
  alias Valimc.Entity.MobTicks

  # Fewer mobs than this take their turns in less time than a process for
  # them costs.
  @worth 4
  # A group this far behind has no cores to spare, and would look through
  # its mailbox for each result.
  @behind 1000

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

  @doc "The sections `keys` in classes, any two of one at least three apart; both in order."
  @spec apart([key]) :: [[key]]
  def apart(keys) do
    keys
    |> Enum.group_by(fn {x, z} -> {Integer.mod(x, 3), Integer.mod(z, 3)} end)
    |> Enum.sort()
    |> Enum.map(fn {_, class} -> Enum.sort(class) end)
  end

  @doc "What the turns of `calls` (`[{key, call}]`) did, by key."
  @spec run([{key, call}]) :: %{key => term}
  def run(calls) do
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

  # The heaviest runs here, with those too light for a process.
  defp side_by_side(calls) do
    [first | rest] = Enum.sort_by(calls, &weight/1, :desc)
    {others, light} = Enum.split_with(rest, &(weight(&1) >= @worth))
    running = for call <- others, do: spawn_monitor(fn -> exit({:turned, turn(call)}) end)
    here = Enum.map([first | light], &turn/1)

    for {_, ref} <- running, into: Map.new(here) do
      receive do
        {:DOWN, ^ref, :process, _, {:turned, turned}} -> turned
        {:DOWN, ^ref, :process, _, reason} -> exit(reason)
      end
    end
  end

  defp weight({_, call}), do: Map.get(call.extra, :units, 16)
end
