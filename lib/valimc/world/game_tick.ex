defmodule Valimc.World.GameTick do
  @moduledoc """
  The world's game tick (VMC-077j): the world clock's game time, published in
  an atomic counter so every group process numbers its ticks from it. Vanilla
  keeps one game time for the whole server; groups that merge therefore share
  their tick numbers and their scheduled ticks need no offsets.

  The processes of `@watchers` may each ask for the next tick (`watch/1`, VMC-053r1);
  while nobody does, that costs the clock one read of the counter's array.
  """
  import Bitwise, only: [&&&: 2, |||: 2]

  @key {__MODULE__, :counter}
  # Who may ask: functions and command blocks, and the tests of packs (VMC-053r7).
  @watchers %{commands: 1, tests: 2}

  @doc "Create the counter; the application owns it."
  def init! do
    :persistent_term.put(@key, :atomics.new(2, signed: true))
    :ok
  end

  @doc "The current game tick (0 before the world clock publishes one)."
  def current do
    case :persistent_term.get(@key, nil) do
      nil -> 0
      counter -> :atomics.get(counter, 1)
    end
  end

  @doc "The world clock's game time moved to `tick`."
  def put(tick) do
    with counter when counter != nil <- :persistent_term.get(@key, nil) do
      :atomics.put(counter, 1, tick)

      asked = if :atomics.get(counter, 2) == 0, do: 0, else: :atomics.exchange(counter, 2, 0)

      if asked != 0 do
        for {watcher, bit} <- @watchers,
            (asked &&& bit) != 0,
            do: send(:persistent_term.get({__MODULE__, watcher}), {:game_tick, tick})
      end
    end

    :ok
  end

  @doc "Makes the caller the process that `watch/1` of `watcher` is for."
  def watcher(watcher \\ :commands) when is_map_key(@watchers, watcher),
    do: :persistent_term.put({__MODULE__, watcher}, self())

  @doc "Sends `watcher` `{:game_tick, tick}` at the next tick, once."
  def watch(watcher \\ :commands) do
    counter = :persistent_term.get(@key)
    ask(counter, :atomics.get(counter, 2), Map.fetch!(@watchers, watcher))
  end

  defp ask(_counter, asked, bit) when (asked &&& bit) != 0, do: :ok

  defp ask(counter, asked, bit) do
    case :atomics.compare_exchange(counter, 2, asked, asked ||| bit) do
      :ok -> :ok
      now -> ask(counter, now, bit)
    end
  end
end
