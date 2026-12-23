defmodule Valimc.World.GameTick do
  @moduledoc """
  The world's game tick (VMC-077j): the world clock's game time, published in
  an atomic counter so every group process numbers its ticks from it. Vanilla
  keeps one game time for the whole server; groups that merge therefore share
  their tick numbers and their scheduled ticks need no offsets.

  One process may ask for the next tick (`watch/0`, VMC-053r1); while nobody
  does, that costs the clock one read of the counter's array.
  """
  @key {__MODULE__, :counter}
  @watcher {__MODULE__, :watcher}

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

      if :atomics.get(counter, 2) == 1 and :atomics.exchange(counter, 2, 0) == 1,
        do: send(:persistent_term.get(@watcher), {:game_tick, tick})
    end

    :ok
  end

  @doc "Makes the caller the process that `watch/0` is for."
  def watcher, do: :persistent_term.put(@watcher, self())

  @doc "Sends the watcher `{:game_tick, tick}` at the next tick, once."
  def watch, do: :atomics.put(:persistent_term.get(@key), 2, 1)
end
