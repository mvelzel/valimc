defmodule Valimc.Storage.Backups do
  @moduledoc """
  The server's backups (VMC-055a): one at a time, on `/backup` or every
  `backup_hours`, keeping the newest `backup_keep`. The copying is a task of its
  own; its end is told to whoever asked and to the log.
  """
  use GenServer
  require Logger
  alias Valimc.Storage.Backup

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  Start a backup. `notify` gets `{:ok, manifest}` or `{:error, reason}` when it
  ends. `{:error, :running}` when one is, `{:error, :no_world}` without a folder.
  """
  def start(notify), do: GenServer.call(__MODULE__, {:start, notify})

  @doc "`%{running: seconds | nil, last: nil | {:ok, manifest} | {:error, reason}}`"
  def status, do: GenServer.call(__MODULE__, :status)

  @doc "The folder backups go to: `backup_path`, else `backups` beside the world."
  def directory do
    Valimc.config(:backup_path) ||
      case Valimc.config(:world_path) do
        nil -> nil
        world -> Path.join(Path.dirname(Path.expand(world)), "backups")
      end
  end

  @impl true
  def init(_) do
    schedule()
    {:ok, %{task: nil, started: nil, notify: nil, last: nil}}
  end

  defp schedule do
    case Valimc.config(:backup_hours) do
      hours when is_number(hours) and hours > 0 ->
        Process.send_after(self(), :due, round(hours * 3_600_000))

      _ ->
        :ok
    end
  end

  @impl true
  def handle_call({:start, notify}, _from, state) do
    case begin(state, notify) do
      {:ok, state} -> {:reply, :ok, state}
      error -> {:reply, error, state}
    end
  end

  def handle_call(:status, _from, state) do
    running = state.task && div(System.monotonic_time(:millisecond) - state.started, 1000)
    {:reply, %{running: running, last: state.last}, state}
  end

  @impl true
  def handle_info(:due, state) do
    schedule()

    case begin(state, fn _ -> :ok end) do
      {:ok, state} -> {:noreply, state}
      _ -> {:noreply, state}
    end
  end

  def handle_info({ref, result}, %{task: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, ended(state, result)}
  end

  def handle_info({:DOWN, ref, _, _, reason}, %{task: %{ref: ref}} = state),
    do: {:noreply, ended(state, {:error, {:crashed, reason}})}

  def handle_info(_, state), do: {:noreply, state}

  defp begin(%{task: nil} = state, notify) do
    case Valimc.config(:world_path) do
      nil ->
        {:error, :no_world}

      world ->
        directory = directory()
        keep = Valimc.config(:backup_keep)

        task =
          Task.Supervisor.async_nolink(Valimc.BackupWorkers, fn ->
            with {:ok, _} = done <- Backup.run(Path.expand(world), directory) do
              Backup.prune(directory, keep)
              done
            end
          end)

        {:ok, %{state | task: task, notify: notify, started: System.monotonic_time(:millisecond)}}
    end
  end

  defp begin(_state, _notify), do: {:error, :running}

  defp ended(state, result) do
    last =
      case result do
        {:ok, manifest} ->
          Logger.info(
            "Backup #{manifest["name"]}: #{div(manifest["bytes"], 1_048_576)} MiB in " <>
              "#{manifest["milliseconds"]} ms, log stood still #{manifest["cut_microseconds"]} µs"
          )

          {:ok, Map.delete(manifest, "files")}

        {:error, reason} ->
          Logger.error("Backup failed: #{inspect(reason)}")
          {:error, reason}
      end

    notify = state.notify
    {:ok, _} = Task.Supervisor.start_child(Valimc.BackupWorkers, fn -> notify.(last) end)
    %{state | task: nil, notify: nil, started: nil, last: last}
  end
end
