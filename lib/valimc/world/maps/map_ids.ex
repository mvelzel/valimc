defmodule Valimc.World.Maps.MapIds do
  @moduledoc """
  The ids of new maps (VMC-051d1, `MapIndex`): a counter anyone draws from
  without a call. The file holds an id at or past every one given out: this
  owner moves it ahead by a block at a time, so a crash skips ids and never
  gives one out twice; a clean stop writes the last one itself.
  """
  use GenServer
  alias Valimc.World.Maps.MapFiles

  @block 64
  @key {__MODULE__, :counters}

  @doc "The next id."
  def next do
    counters = :persistent_term.get(@key)
    id = :atomics.add_get(counters, 1, 1)
    reserved = :atomics.get(counters, 2)

    cond do
      id > reserved -> :ok = GenServer.call(__MODULE__, {:reserve, id}, :infinity)
      id > reserved - div(@block, 2) -> GenServer.cast(__MODULE__, {:reserve, id})
      true -> :ok
    end

    id
  end

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    dir = opts[:dir]

    # An owner that starts again finds the counter where it was.
    counters =
      with nil <- :persistent_term.get(@key, nil) do
        counters = :atomics.new(2, signed: true)
        :persistent_term.put(@key, counters)
        :atomics.put(counters, 1, MapFiles.last_id(dir))
        counters
      end

    :atomics.put(counters, 2, MapFiles.last_id(dir))
    {:ok, %{dir: dir, counters: counters}}
  end

  @impl true
  def handle_call({:reserve, id}, _from, state), do: {:reply, reserve(state, id), state}

  @impl true
  def handle_cast({:reserve, id}, state) do
    reserve(state, id)
    {:noreply, state}
  end

  @impl true
  def handle_info(_message, state), do: {:noreply, state}

  defp reserve(state, id) do
    if id > :atomics.get(state.counters, 2) - div(@block, 2) do
      last = max(id, :atomics.get(state.counters, 1)) + @block
      :ok = write(state.dir, last)
      :atomics.put(state.counters, 2, last)
    end

    :ok
  end

  defp write(nil, _last), do: :ok
  defp write(dir, last), do: MapFiles.write_last_id(dir, last)

  @impl true
  def terminate(_reason, state) do
    last = :atomics.get(state.counters, 1)
    if last != MapFiles.last_id(state.dir), do: write(state.dir, last)
    :ok
  end
end
