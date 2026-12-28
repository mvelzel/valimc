defmodule Valimc.World.LoadTurns do
  @moduledoc """
  Sections load as many at a time as there are cores (VMC-100). Each reads its
  whole checkpoint, which then takes a core a while to decode: when fifty players
  joined at once, two hundred files waited in memory for theirs.
  """

  # Erlang loses messages otherwise (docs/architecture.md, Processes that wait).
  @compile :no_recv_opt
  use GenServer

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "What `load` gives, once it is the caller's turn, in the order they asked."
  def take(server \\ __MODULE__, load) do
    :ok = GenServer.call(server, :enter, :infinity)

    try do
      load.()
    after
      GenServer.cast(server, {:leave, self()})
    end
  end

  @impl true
  def init(opts) do
    turns = Keyword.get(opts, :turns, System.schedulers_online())
    {:ok, %{free: turns, waiting: :queue.new(), inside: %{}}}
  end

  @impl true
  def handle_call(:enter, from, state),
    do: {:noreply, admit(%{state | waiting: :queue.in(from, state.waiting)})}

  @impl true
  def handle_cast({:leave, pid}, state), do: {:noreply, left(state, pid)}

  @impl true
  def handle_info({:DOWN, _, :process, pid, _}, state), do: {:noreply, left(state, pid)}

  defp left(state, pid) do
    case Map.pop(state.inside, pid) do
      {nil, _} ->
        state

      {monitor, inside} ->
        Process.demonitor(monitor, [:flush])
        admit(%{state | free: state.free + 1, inside: inside})
    end
  end

  # One that died as it waited is let in, and gone at once.
  defp admit(%{free: 0} = state), do: state

  defp admit(state) do
    case :queue.out(state.waiting) do
      {:empty, _} ->
        state

      {{:value, {pid, _} = from}, waiting} ->
        GenServer.reply(from, :ok)
        inside = Map.put(state.inside, pid, Process.monitor(pid))
        admit(%{state | free: state.free - 1, waiting: waiting, inside: inside})
    end
  end
end
