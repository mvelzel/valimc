defmodule Valimc.Player.Backlog do
  @moduledoc """
  Ends the connections that cannot keep up. Whoever sends to a connection
  just sends: reading its mailbox's length waits for that connection, and a
  group that did so for each of a hundred players at each block change spent
  its time there (VMC-057b). One process looks at every connection twice a
  second instead. One with more than `:max_mailbox` messages at two looks in
  a row is asked to stop (`{:shutdown, :overloaded}`, so its last save runs),
  and killed if it cannot.
  """
  use GenServer
  alias Valimc.Player.PlayerList

  @every_ms 500

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(_) do
    Process.send_after(self(), :look, @every_ms)
    {:ok, %{behind: MapSet.new(), stopped: MapSet.new()}}
  end

  @impl true
  def handle_info(:look, state) do
    Process.send_after(self(), :look, @every_ms)
    limit = Valimc.config(:max_mailbox)
    pids = PlayerList.connections()
    behind = pids |> Enum.filter(&(waiting(&1) > limit)) |> MapSet.new()
    stopped = MapSet.intersection(state.stopped, MapSet.new(pids))

    slow =
      behind |> MapSet.intersection(state.behind) |> MapSet.difference(stopped)

    Enum.each(slow, &stop/1)
    {:noreply, %{behind: behind, stopped: MapSet.union(stopped, slow)}}
  end

  defp stop(pid) do
    Valimc.Data.Metrics.add(:slow_clients_disconnected)
    Process.exit(pid, {:shutdown, :overloaded})
    :timer.kill_after(Valimc.config(:overload_kill_ms), pid)
  end

  defp waiting(pid) do
    case Process.info(pid, :message_queue_len) do
      {_, waiting} -> waiting
      nil -> 0
    end
  end
end
