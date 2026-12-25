defmodule Valimc.Commands.BlockRuns do
  @moduledoc """
  The runner of one group's command blocks (VMC-053r2), started when its first
  one runs and gone with the group (`Valimc.World.CommandRuns`).

  A run, a block's command and the chain behind it, is one task of
  `Valimc.CommandWorkers`. The runs of a group go one after another, each to
  its end, in the order the group gave them; those of different groups go side
  by side. A repeating block whose last run is not over skips its turn, so
  commands slower than a tick run less often and queue nothing; at most
  #{4096} other runs wait.
  """

  # Erlang loses messages otherwise (docs/architecture.md, Processes that wait).
  @compile :no_recv_opt
  use GenServer
  require Logger
  alias Valimc.Commands
  alias Valimc.Commands.Source
  alias Valimc.Text
  alias Valimc.Text.Render
  alias Valimc.World.CommandRuns

  @supervisor Valimc.CommandBlockRunners
  @waiting 4096
  @deadline 60_000

  @doc "What starts the runners, and names them to the world."
  def supervisor do
    CommandRuns.runner(&__MODULE__.mine/0)
    {DynamicSupervisor, name: @supervisor, strategy: :one_for_one}
  end

  @doc "The runner of the calling group, or nil when none can start."
  def mine do
    with pid when is_pid(pid) <- Process.get(__MODULE__), true <- Process.alive?(pid) do
      pid
    else
      _ ->
        case DynamicSupervisor.start_child(@supervisor, {__MODULE__, self()}) do
          {:ok, pid} ->
            Process.put(__MODULE__, pid)
            pid

          {:error, reason} ->
            Logger.error("Command blocks cannot run: #{inspect(reason)}")
            nil
        end
    end
  end

  @doc "Whether a runner has something to run (tests and checks)."
  def busy? do
    for({_, pid, _, _} <- DynamicSupervisor.which_children(@supervisor), is_pid(pid), do: pid)
    |> Enum.any?(&(:sys.get_state(&1).task != nil))
  end

  def child_spec(group),
    do: %{id: __MODULE__, start: {__MODULE__, :start_link, [group]}, restart: :temporary}

  def start_link(group), do: GenServer.start_link(__MODULE__, group)

  @impl true
  def init(group) do
    Process.monitor(group)
    {:ok, %{group: group, queue: :queue.new(), size: 0, repeating: MapSet.new(), task: nil}}
  end

  @impl true
  def handle_info({:run, %{key: key, repeat: repeat} = run}, state) do
    cond do
      repeat and MapSet.member?(state.repeating, key) ->
        {:noreply, state}

      state.size >= @waiting ->
        Logger.warning("Too many command blocks wait to run; one of #{inspect(key)} does not")
        {:noreply, state}

      true ->
        repeating = if repeat, do: MapSet.put(state.repeating, key), else: state.repeating
        state = %{state | queue: :queue.in(run, state.queue), size: state.size + 1}
        {:noreply, next(%{state | repeating: repeating})}
    end
  end

  def handle_info({ref, :ok}, %{task: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, done(state)}
  end

  def handle_info({:DOWN, ref, :process, _, reason}, %{task: %{ref: ref, run: run}} = state) do
    Logger.error(
      "The command block at #{inspect(run.key)} ended early: #{Exception.format_exit(reason)}"
    )

    {:noreply, done(state)}
  end

  def handle_info({:DOWN, _ref, :process, group, _reason}, %{group: group} = state),
    do: {:stop, :normal, state}

  def handle_info({:deadline, ref}, %{task: %{ref: ref, pid: pid}} = state) do
    Task.Supervisor.terminate_child(Valimc.CommandWorkers, pid)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp done(%{task: %{timer: timer, run: run}} = state) do
    Process.cancel_timer(timer)
    next(%{state | task: nil, repeating: MapSet.delete(state.repeating, run.key)})
  end

  defp next(%{task: nil, size: size} = state) when size > 0 do
    {{:value, run}, queue} = :queue.out(state.queue)
    task = Task.Supervisor.async_nolink(Valimc.CommandWorkers, fn -> follow(run.next) end)
    timer = Process.send_after(self(), {:deadline, task.ref}, @deadline)

    %{
      state
      | queue: queue,
        size: size - 1,
        task: %{ref: task.ref, pid: task.pid, timer: timer, run: run}
    }
  end

  defp next(state), do: state

  # ## A run

  defp follow(:done), do: :ok
  defp follow({:run, job}), do: job |> perform() |> job.then.() |> follow()

  defp follow({:step, dimension, position, request}),
    do: dimension |> CommandRuns.step(position, request) |> follow()

  # A structure block with power (VMC-054c).
  defp follow({:structure, dimension, position}),
    do: Valimc.Commands.Structures.triggered(dimension, position)

  @doc """
  Runs a `t:Valimc.World.CommandRuns.next/0` job's command in the calling
  process: how often it succeeded, and the last it said, after the time.
  """
  def perform(job) do
    ref = make_ref()
    count = :counters.new(1, [])

    source =
      Source.with_callback(
        %Source{
          kind: :command_block,
          level: 2,
          name: Render.string(job.name),
          display: job.name,
          position: job.position,
          rotation: job.rotation,
          dimension: job.dimension,
          time: job.time,
          silent: not job.track,
          sink: {:components, self(), ref}
        },
        fn success, _result -> if success, do: :counters.add(count, 1, 1) end
      )

    Commands.run(source, String.replace_prefix(job.command, "/", ""))
    output = last(ref, nil)
    {:counters.get(count, 1), output && said(output)}
  end

  defp last(ref, output) do
    receive do
      {^ref, message} -> last(ref, message)
    after
      0 -> output
    end
  end

  defp said(message) do
    {{_, _, _}, {hour, minute, second}} = :calendar.local_time()

    time =
      Enum.map_join([hour, minute, second], ":", &String.pad_leading("#{&1}", 2, "0"))

    Text.append(Text.literal("[#{time}] "), message)
  end
end
