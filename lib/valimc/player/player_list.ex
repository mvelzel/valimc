defmodule Valimc.Player.PlayerList do
  alias Valimc.Data.Grid
  alias Valimc.World.Outbox
  use GenServer

  @latencies_ms 30_000

  @moduledoc "Admission and lifecycle only. Spatial updates and packet traffic bypass this process."
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def join(player, bypass_limit \\ false),
    do: GenServer.call(__MODULE__, {:join, player, bypass_limit})

  def ready(pid), do: GenServer.call(__MODULE__, {:ready, pid})
  def count, do: :ets.info(__MODULE__, :size)

  def all do
    settle()
    for({_, player} <- :ets.tab2list(__MODULE__), player.ready, do: player)
  end

  @doc "At most `count` of the ready players, in no order: `[{uuid, name, allows listing}]`."
  def sample(count) do
    row = %{ready: true, uuid: :"$1", name: :"$2", allows_listing: :"$3"}

    __MODULE__
    |> :ets.select([{{:_, row}, [], [{{:"$1", :"$2", :"$3"}}]}])
    |> Enum.take_random(count)
  end

  @doc "The names of the ready players."
  def names,
    do: :ets.select(__MODULE__, [{{:_, %{ready: true, name: :"$1"}}, [], [:"$1"]}])

  @doc "The ready player `uuid`: `{connection, player}`, or nil."
  def find(uuid) do
    settle()
    List.first(:ets.select(__MODULE__, [{{:_, %{ready: true, uuid: uuid}}, [], [:"$_"]}]))
  end

  @doc "Those of `uuids` that play in `dimension`: `[{uuid, game mode}]`."
  def among(uuids, dimension) do
    settle()
    row = %{ready: true, uuid: :"$1", dimension: dimension, game_mode: %{current: :"$2"}}
    players = :ets.select(__MODULE__, [{{:_, row}, [], [{{:"$1", :"$2"}}]}])
    Enum.filter(players, fn {uuid, _} -> uuid in uuids end)
  end

  @held {__MODULE__, :held}

  @doc """
  From now until `release/0` this process' `update/2` waits: a callback that
  changes its player several times writes the whole row once. What the
  process reads or sends meanwhile writes it first (VMC-057b).
  """
  def hold, do: Process.put(@held, :none)

  @doc "Write what `update/2` held, and hold no more."
  def release do
    case Process.delete(@held) do
      {pid, player} -> write(pid, player)
      _ -> :ok
    end
  end

  @doc "Write what `update/2` held so far."
  def settle do
    case Process.get(@held) do
      {pid, player} ->
        Process.put(@held, :none)
        write(pid, player)

      _ ->
        :ok
    end
  end

  def update(pid, player) do
    case Process.get(@held) do
      nil ->
        write(pid, player)

      {other, _} when other != pid ->
        settle()
        update(pid, player)

      _ ->
        Process.put(@held, {pid, player})
        :ok
    end
  end

  # The row of a connection that is gone stays gone. A ready player's section
  # is beside its row, which is never read back to be written.
  defp write(pid, player) do
    if :ets.update_element(__MODULE__, pid, {2, player}) do
      key = spatial_key(player)

      case :ets.lookup(Valimc.SpatialIndex, {:of, pid}) do
        [{_, old}] when old != key -> place(pid, old, key)
        _ -> :ok
      end
    end

    :ok
  end

  defp place(pid, old, key) do
    :ets.insert(Valimc.SpatialIndex, [{{key, pid}}, {{:of, pid}, key}])
    :ets.delete(Valimc.SpatialIndex, {old, pid})
  end

  @doc "Players in the sections `regions` (routing keys)."
  def nearby(regions) do
    settle()

    for key <- regions, pid <- in_section(key), into: MapSet.new(), do: pid
  end

  @doc "The players in the section `key` (a routing key)."
  def in_section({_, _, _} = key),
    do: :ets.select(Valimc.SpatialIndex, [{{{key, :"$1"}}, [], [:"$1"]}])

  @doc """
  Players that may see `player`: those in the sections within the server's
  view distance of it. Each one's connection still checks that it tracks
  `player` before it sends anything about it.
  """
  def around(%{x: x, z: z} = player) do
    view = {Grid.chunk_key(x, z), Valimc.Player.ChunkView.server_distance()}
    nearby(Valimc.Player.ChunkView.regions(view, Map.get(player, :dimension, :overworld)))
  end

  @doc "Whether anyone but the connection `own` is within `range` blocks of `player`."
  def near?(%{x: x, y: y, z: z} = player, own, range) do
    dimension = Map.get(player, :dimension, :overworld)

    keys =
      for dx <- [-range, range], dz <- [-range, range] do
        Grid.section(dimension, Grid.chunk_key(x + dx, z + dz))
      end

    keys
    |> Enum.uniq()
    |> Enum.any?(&near?({&1, 0}, own, {x, y, z}, range * range))
  end

  # One after another (a number is before every process): in a crowd the first
  # is near, and the others need not be read.
  defp near?({key, _} = last, own, at, square) do
    case :ets.next(Valimc.SpatialIndex, last) do
      {^key, pid} = next ->
        (pid != own and within?(pid, at, square)) or near?(next, own, at, square)

      _ ->
        false
    end
  end

  # Only the place is read, not the whole player.
  defp within?(pid, {x, y, z}, square) do
    case :ets.select(__MODULE__, [{{pid, %{x: :"$1", y: :"$2", z: :"$3"}}, [], [:"$$"]}]) do
      [[ox, oy, oz]] ->
        {dx, dy, dz} = {ox - x, oy - y, oz - z}
        dx * dx + dy * dy + dz * dz < square

      [] ->
        false
    end
  end

  @doc """
  The ready players of `dimension` that are not spectators, as
  `[{connection, uuid}]` (who counts toward a night's sleep, VMC-040a).
  """
  def active(dimension) do
    settle()

    :ets.select(__MODULE__, [
      {{:"$1", %{ready: true, uuid: :"$2", dimension: :"$3", game_mode: %{current: :"$4"}}},
       [{:==, :"$3", dimension}, {:"=/=", :"$4", :spectator}], [{{:"$1", :"$2"}}]}
    ])
  end

  @doc "The ping the tab list shows of a player: its answers' times, smoothed as vanilla does."
  def latency(pid), do: :ets.lookup_element(Valimc.Latencies, pid, 2, 0)

  @doc "The client of the connection `pid` answered a keepalive after `rtt` milliseconds."
  def answered(pid, rtt),
    do: :ets.insert(Valimc.Latencies, {pid, div(latency(pid) * 3 + rtt, 4)})

  def get(pid) do
    settle()

    case :ets.lookup(__MODULE__, pid) do
      [{_, %{ready: true} = player}] -> {:ok, player}
      _ -> :error
    end
  end

  # The section the player is in (VMC-026b, VMC-077j).
  defp spatial_key(player),
    do:
      Grid.section(
        Map.get(player, :dimension, :overworld),
        Grid.chunk_key(player.x, player.z)
      )

  def broadcast(event, except \\ nil) do
    # Select only ready pids; copying every full player map would make chat O(N * state).
    for pid <- :ets.select(__MODULE__, [{{:"$1", %{ready: true}}, [], [:"$1"]}]),
        pid != except,
        do: deliver(pid, event)

    :ok
  end

  @doc """
  Send `event` to an online player's process. One too slow to keep up is
  ended (`Valimc.Player.Backlog`).
  """
  def deliver(pid, event) do
    Outbox.to(pid, {:event, event})
  end

  @doc "Every connection past its login."
  def connections, do: :ets.select(__MODULE__, [{{:"$1", :_}, [], [:"$1"]}])

  @impl true
  def init(_) do
    :ets.new(__MODULE__, [
      :named_table,
      :public,
      :set,
      read_concurrency: true,
      write_concurrency: true
    ])

    # `{{section, pid}}` for who is where, and `{{:of, pid}, section}`.
    :ets.new(Valimc.SpatialIndex, [
      :named_table,
      :public,
      :ordered_set,
      read_concurrency: true,
      write_concurrency: true
    ])

    :ets.new(Valimc.Latencies, [:named_table, :public, :set, write_concurrency: true])
    :ets.new(Outbox.readers(), [:named_table, :public, :set, read_concurrency: true])
    Process.send_after(self(), :latencies, @latencies_ms)
    {:ok, %{names: %{}, monitors: %{}}}
  end

  defp same_profile?(pid, uuid) do
    case :ets.lookup(__MODULE__, pid) do
      [{^pid, %{uuid: ^uuid}}] -> true
      _ -> false
    end
  end

  @impl true
  def handle_call({:join, player, bypass_limit}, _from, state) do
    key = String.downcase(player.name)

    existing = state.names[key]

    cond do
      # The same profile again (VMC-010e): the caller replaces that session.
      existing != nil and same_profile?(existing, player.uuid) ->
        {:reply, {:error, {:duplicate, existing}}, state}

      existing != nil ->
        {:reply, {:error, "That name is already connected"}, state}

      count() >= Valimc.config(:max_players) and not bypass_limit ->
        {:reply, {:error, :full}, state}

      true ->
        ref = Process.monitor(player.pid)
        :ets.insert(__MODULE__, {player.pid, player})

        {:reply, :ok,
         %{
           state
           | names: Map.put(state.names, key, player.pid),
             monitors: Map.put(state.monitors, ref, key)
         }}
    end
  end

  def handle_call({:ready, pid}, _from, state) do
    [{^pid, player}] = :ets.lookup(__MODULE__, pid)
    existing = all()
    player = %{player | ready: true}
    :ets.insert(__MODULE__, {pid, player})
    key = spatial_key(player)
    :ets.insert(Valimc.SpatialIndex, [{{key, pid}}, {{:of, pid}, key}])

    for other <- existing do
      deliver(other.pid, {:player_joined, player})
    end

    {:reply, existing, state}
  end

  # Every player's ping to every client (`PlayerList.SEND_PLAYER_INFO_INTERVAL`).
  @impl true
  def handle_info(:latencies, state) do
    Process.send_after(self(), :latencies, @latencies_ms)

    case :ets.select(__MODULE__, [{{:"$1", %{ready: true, uuid: :"$2"}}, [], [{{:"$1", :"$2"}}]}]) do
      [] ->
        :ok

      players ->
        latencies = for {pid, uuid} <- players, do: {uuid, latency(pid)}
        broadcast({:player_info, Valimc.Player.Packets.info_latency(latencies)})
    end

    {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, pid, _}, state) do
    :ets.delete(Valimc.Latencies, pid)
    :ets.delete(Outbox.readers(), pid)
    :ets.match_delete(Valimc.SpatialIndex, {{:_, pid}})
    :ets.delete(Valimc.SpatialIndex, {:of, pid})
    Valimc.World.Waypoints.drop(pid)

    case :ets.take(__MODULE__, pid) do
      [{_, %{ready: true} = player}] -> broadcast({:player_left, player})
      _ -> :ok
    end

    {key, monitors} = Map.pop(state.monitors, ref)
    {:noreply, %{state | monitors: monitors, names: Map.delete(state.names, key)}}
  end
end
