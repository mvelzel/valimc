defmodule Valimc.Commands.GameLoop do
  @moduledoc """
  What the server itself runs as the game ticks (`ServerFunctionManager.tick`
  and `TimerQueue`, VMC-053r1): the functions `/schedule` put off, those of
  `#minecraft:load` after a start or a reload, and those of `#minecraft:tick`.

  This owner holds the schedule and starts one task per game tick, in
  `Valimc.CommandWorkers`, that runs them in vanilla's order: the load
  functions, the tick functions, then what is due by time and by age, each to
  its end before the next. The task reads and writes the world as any command does,
  so groups tick on meanwhile. While it runs no other starts: a run that is
  longer than a tick lowers how often the functions run, it queues nothing.

  It hears of a tick only when there is something to run
  (`Valimc.World.GameTick.watch/0`): a world without functions costs nothing.
  """
  use GenServer
  require Logger
  alias Valimc.Commands.{Functions, Source}
  alias Valimc.World.{DelayedWrite, GameTick, ScheduledEvents}

  @deadline 60_000
  @tick "minecraft:tick"
  @load "minecraft:load"

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Runs the function or tag `id` (`#` before a tag's) at game tick `time`,
  once however often it is asked for; `replace` drops its other times.
  """
  def schedule(id, time, replace),
    do: GenServer.call(__MODULE__, {:schedule, id, time, replace}, :infinity)

  @doc "Drops every time of `id`: how many."
  def clear(id), do: GenServer.call(__MODULE__, {:clear, id}, :infinity)

  @doc "The IDs with a time."
  def scheduled, do: GenServer.call(__MODULE__, :scheduled, :infinity)

  @doc "The library changed: `#minecraft:load` runs at the next tick."
  def reloaded, do: GenServer.cast(__MODULE__, :reloaded)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    base = Keyword.get(opts, :dir, Valimc.config(:world_path))
    path = base && ScheduledEvents.path(base)

    case if(path, do: ScheduledEvents.read(path), else: {:ok, []}) do
      {:ok, events} ->
        GameTick.watcher()

        # `events` are `{time, age, id}`, so their order is that of the set.
        state = %{
          events: :gb_sets.new(),
          age: 0,
          load: true,
          task: nil,
          writes: nil
        }

        state = Enum.reduce(events, state, fn {time, id}, state -> put(state, id, time) end)
        {:ok, watch(%{state | writes: writes(path)})}

      {:error, reason} ->
        {:stop, {:scheduled_events_unavailable, reason}}
    end
  end

  # The task that writes reads the events where they are: here.
  defp writes(nil), do: DelayedWrite.new(nil)

  defp writes(path) do
    owner = self()

    DelayedWrite.new(fn _parts ->
      events =
        if self() == owner,
          do: Process.get(:events, []),
          else: GenServer.call(owner, :events, :infinity)

      ScheduledEvents.write(path, events)
    end)
  end

  @impl true
  def handle_call({:schedule, id, time, replace}, _from, state) do
    state = if replace, do: elem(drop(state, id), 1), else: state
    {:reply, :ok, state |> put(id, time) |> changed() |> watch()}
  end

  def handle_call({:clear, id}, _from, state) do
    {count, state} = drop(state, id)
    {:reply, count, if(count > 0, do: changed(state), else: state)}
  end

  def handle_call(:scheduled, _from, state) do
    ids = for {_time, _age, id} <- :gb_sets.to_list(state.events), uniq: true, do: id
    {:reply, ids, state}
  end

  def handle_call(:events, _from, state), do: {:reply, saved(state), state}

  # The next event due at `tick`, taken out: one it schedules for now is due too.
  def handle_call({:due, tick}, _from, state) do
    with false <- :gb_sets.is_empty(state.events),
         {{time, _age, id}, events} when time <= tick <- :gb_sets.take_smallest(state.events) do
      {:reply, id, changed(%{state | events: events})}
    else
      _ -> {:reply, nil, state}
    end
  end

  @impl true
  def handle_cast(:reloaded, state), do: {:noreply, watch(%{state | load: true})}

  @impl true
  def handle_info({:game_tick, tick}, %{task: nil} = state) do
    load = state.load
    owner = self()

    task =
      Task.Supervisor.async_nolink(Valimc.CommandWorkers, fn -> run(owner, tick, load) end)

    timer = Process.send_after(self(), {:deadline, task.ref}, @deadline)
    {:noreply, %{state | load: false, task: {task, timer}}}
  end

  def handle_info({:game_tick, _tick}, state), do: {:noreply, state}

  def handle_info({ref, :ok}, %{task: {%{ref: ref}, _}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, done(state)}
  end

  def handle_info({:DOWN, ref, :process, _, reason}, %{task: {%{ref: ref}, _}} = state) do
    Logger.error("The functions of a tick ended early: #{Exception.format_exit(reason)}")
    {:noreply, done(state)}
  end

  def handle_info({:deadline, ref}, %{task: {%{ref: ref} = task, _}} = state) do
    Task.Supervisor.terminate_child(Valimc.CommandWorkers, task.pid)
    {:noreply, state}
  end

  def handle_info({:deadline, _ref}, state), do: {:noreply, state}

  def handle_info(message, state),
    do: {:noreply, %{state | writes: DelayedWrite.handle(state.writes, message)}}

  @impl true
  def terminate(_reason, state) do
    Process.put(:events, saved(state))
    DelayedWrite.flush(state.writes)
  end

  defp done(%{task: {_, timer}} = state) do
    Process.cancel_timer(timer)
    watch(%{state | task: nil})
  end

  # Asks for the next tick when it has something to run.
  defp watch(%{task: nil} = state) do
    if not :gb_sets.is_empty(state.events) or Functions.tag(@tick) != [] or
         (state.load and Functions.tag(@load) != []),
       do: GameTick.watch()

    state
  end

  defp watch(state), do: state

  defp put(state, id, time) do
    if Enum.any?(:gb_sets.to_list(state.events), &match?({^time, _, ^id}, &1)) do
      state
    else
      age = state.age + 1
      %{state | age: age, events: :gb_sets.add({time, age, id}, state.events)}
    end
  end

  defp drop(state, id) do
    {dropped, kept} =
      Enum.split_with(:gb_sets.to_list(state.events), &match?({_, _, ^id}, &1))

    {length(dropped), %{state | events: :gb_sets.from_ordset(kept)}}
  end

  defp changed(state), do: %{state | writes: DelayedWrite.changed(state.writes, [:events])}

  # ## A tick

  # `tickServer`: the functions still see the time before the tick, and what is
  # due comes once it has moved on. A function put off by one tick in the first
  # part runs in the second.
  defp run(owner, tick, load) do
    source = %{Source.console() | level: 2, silent: true, time: tick - 1}
    if load, do: run_tag(@load, source)
    run_tag(@tick, source)
    run_due(owner, tick, %{source | time: tick})
  end

  defp run_due(owner, tick, source) do
    case GenServer.call(owner, {:due, tick}, :infinity) do
      nil ->
        :ok

      "#" <> tag ->
        run_tag(tag, source)
        run_due(owner, tick, source)

      id ->
        with %{} = function <- Functions.get(id), do: run_function(function, source)
        run_due(owner, tick, source)
    end
  end

  defp run_tag(id, source), do: Enum.each(Functions.tag(id), &run_function(&1, source))

  # One that fails does not keep the others from running.
  defp run_function(function, source) do
    Functions.run(function, source)
  rescue
    exception ->
      Logger.warning(
        "Failed to execute function #{function.id}: " <>
          Exception.format(:error, exception, __STACKTRACE__)
      )
  catch
    :exit, reason ->
      Logger.warning(
        "Failed to execute function #{function.id}: #{Exception.format_exit(reason)}"
      )
  end

  # In vanilla's own form, `Valimc.World.ScheduledEvents`.
  defp saved(state), do: for({time, _age, id} <- :gb_sets.to_list(state.events), do: {time, id})
end
