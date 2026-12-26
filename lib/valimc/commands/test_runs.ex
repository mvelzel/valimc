defmodule Valimc.Commands.TestRuns do
  @moduledoc """
  The one run of tests the server has at a time (`GameTestTicker`, VMC-053r7), and what is
  left of it: the tests that failed last (`FailedTestTracker`), and what the world was like
  before, so that it is put back even when a run breaks down.

  A run is a process of `Valimc.CommandWorkers` (`Valimc.Commands.TestRun`) that hears of
  each game tick from here.
  """

  # Erlang loses messages otherwise (docs/architecture.md, Processes that wait).
  @compile :no_recv_opt
  use GenServer
  require Logger
  alias Valimc.World.GameTick

  # A run that was told to stop ends its current work first.
  @stopping 60_000

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Stops the run there is, if any, forgets what failed and begins `run`, a function."
  def start(run), do: GenServer.call(__MODULE__, {:start, run}, :infinity)

  @doc "Stops the run there is, and waits until the world is as before."
  def stop, do: GenServer.call(__MODULE__, :stop, :infinity)

  @doc "The tests that failed since a run began, in the order they did."
  def failed, do: GenServer.call(__MODULE__, :failed)

  @doc "Remembers that the test `id` failed."
  def fail(id), do: GenServer.cast(__MODULE__, {:fail, id})

  @doc "What puts the world back as it is now, a function, run if this run cannot; nil once it did."
  def undo(fun), do: GenServer.call(__MODULE__, {:undo, self(), fun}, :infinity)

  @doc "Whether tests run (tests and checks)."
  def running?, do: GenServer.call(__MODULE__, :running?)

  @impl true
  def init(_opts) do
    GameTick.watcher(:tests)
    {:ok, %{run: nil, undo: nil, failed: [], waiting: []}}
  end

  @impl true
  def handle_call({:start, run}, from, %{run: nil} = state) do
    GenServer.reply(from, :ok)
    task = Task.Supervisor.async_nolink(Valimc.CommandWorkers, run)
    GameTick.watch(:tests)
    {:noreply, %{state | run: task, failed: []}}
  end

  def handle_call({:start, _} = request, from, state), do: {:noreply, wait(state, from, request)}
  def handle_call(:stop, _from, %{run: nil} = state), do: {:reply, :ok, state}

  # A function of a test's environment that stops its own run.
  def handle_call(:stop, {pid, _}, %{run: %{pid: pid}} = state) do
    send(pid, :stop)
    {:reply, :ok, state}
  end

  def handle_call(:stop, from, state), do: {:noreply, wait(state, from, :stop)}
  def handle_call(:failed, _from, state), do: {:reply, Enum.reverse(state.failed), state}
  def handle_call(:running?, _from, state), do: {:reply, state.run != nil, state}

  def handle_call({:undo, pid, fun}, _from, state) do
    if state.run != nil and state.run.pid == pid,
      do: {:reply, :ok, %{state | undo: fun}},
      else: {:reply, :ok, state}
  end

  @impl true
  def handle_cast({:fail, id}, state),
    do: {:noreply, %{state | failed: [id | List.delete(state.failed, id)]}}

  @impl true
  def handle_info({:game_tick, tick}, %{run: %{pid: pid}} = state) do
    send(pid, {:game_tick, tick})
    GameTick.watch(:tests)
    {:noreply, state}
  end

  def handle_info({ref, _}, %{run: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, ended(state)}
  end

  def handle_info({:DOWN, ref, :process, _, reason}, %{run: %{ref: ref}} = state) do
    Logger.error("The run of tests ended early: #{Exception.format_exit(reason)}")
    {:noreply, ended(state)}
  end

  def handle_info({:too_long, ref}, %{run: %{ref: ref, pid: pid}} = state) do
    Task.Supervisor.terminate_child(Valimc.CommandWorkers, pid)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp wait(%{run: run} = state, from, request) do
    if state.waiting == [] do
      send(run.pid, :stop)
      Process.send_after(self(), {:too_long, run.ref}, @stopping)
    end

    %{state | waiting: state.waiting ++ [{from, request}]}
  end

  # What it left undone is done before anyone else goes on.
  defp ended(%{undo: undo} = state) when undo != nil do
    task = Task.Supervisor.async_nolink(Valimc.CommandWorkers, undo)
    %{state | run: task, undo: nil}
  end

  defp ended(state) do
    {starts, stops} = Enum.split_with(state.waiting, &match?({_, {:start, _}}, &1))
    for {from, :stop} <- stops, do: GenServer.reply(from, :ok)
    state = %{state | run: nil, waiting: []}

    case starts do
      [] ->
        state

      [{from, request} | later] ->
        {:noreply, state} = handle_call(request, from, state)
        Enum.reduce(later, state, fn {from, request}, state -> wait(state, from, request) end)
    end
  end
end
