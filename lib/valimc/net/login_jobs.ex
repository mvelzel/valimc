defmodule Valimc.Net.LoginJobs do
  @moduledoc """
  Session checks (VMC-077r): the session service is asked by at most `:authentication_workers`
  processes at a time. A job waits for its owner's `activate/1`, runs once and sends
  `{:session_verified, pid, token, result}`; it ends at its deadline, and the pool kills
  it when its owner goes, so an abrupt socket loss frees its slot at once. Admission is a
  call bounded by `:admission_call_ms`: a stalled pool refuses rather than blocking a login.
  """

  # Erlang loses messages otherwise (docs/architecture.md, Processes that wait).
  @compile :no_recv_opt
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Ask the session service whether `name` joined with `digest`, from `address` unless nil."
  def session(owner, token, name, digest, address) do
    service = Valimc.config(:session_service)
    deadline = System.monotonic_time(:millisecond) + Valimc.config(:authentication_timeout_ms)
    admit({:start, owner, token, &service.lookup(name, digest, address, &1), deadline})
  end

  defp admit(request) do
    case GenServer.call(__MODULE__, request, Valimc.config(:admission_call_ms)) do
      {:ok, job} -> {:ok, Map.put(job, :monitor, Process.monitor(job.pid))}
      error -> error
    end
  catch
    :exit, _ -> {:error, :authentication_busy}
  end

  def activate(job), do: send(job.pid, {:verify, job.token})

  def cancel(job) do
    Process.exit(job.pid, :kill)
    GenServer.cast(__MODULE__, {:cancel, job.pid, job.token})
  end

  @impl true
  def init(_) do
    Process.flag(:trap_exit, true)
    {:ok, %{jobs: %{}, limit: Valimc.config(:authentication_workers)}}
  end

  @impl true
  def handle_call({:start, owner, token, work, deadline}, {owner, _}, state) do
    if map_size(state.jobs) >= state.limit or not Process.alive?(owner) or
         System.monotonic_time(:millisecond) >= deadline do
      {:reply, {:error, :authentication_busy}, state}
    else
      {pid, ref} =
        :erlang.spawn_opt(
          fn ->
            timeout = max(deadline - System.monotonic_time(:millisecond), 0)

            receive do
              {:verify, ^token} ->
                send(owner, {:session_verified, self(), token, work.(deadline)})
            after
              timeout -> :ok
            end
          end,
          [:link, :monitor]
        )

      owner_ref = Process.monitor(owner)
      record = %{ref: ref, owner_ref: owner_ref, token: token}
      job = %{pid: pid, token: token, deadline: deadline}
      {:reply, {:ok, job}, %{state | jobs: Map.put(state.jobs, pid, record)}}
    end
  end

  def handle_call(_, _, state), do: {:reply, {:error, :authentication_busy}, state}

  @impl true
  def handle_cast({:cancel, pid, token}, state) do
    case state.jobs[pid] do
      %{token: ^token} -> {:noreply, remove(state, pid)}
      _ -> {:noreply, state}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, state) do
    case Enum.find(state.jobs, fn {_, j} -> ref in [j.ref, j.owner_ref] end) do
      {pid, _} -> {:noreply, remove(state, pid)}
      nil -> {:noreply, state}
    end
  end

  def handle_info({:EXIT, _, _}, state), do: {:noreply, state}

  @impl true
  def terminate(_, state) do
    for {pid, _} <- state.jobs, do: Process.exit(pid, :kill)
  end

  defp remove(state, pid) do
    job = state.jobs[pid]
    Process.demonitor(job.ref, [:flush])
    Process.demonitor(job.owner_ref, [:flush])
    Process.exit(pid, :kill)
    %{state | jobs: Map.delete(state.jobs, pid)}
  end
end
