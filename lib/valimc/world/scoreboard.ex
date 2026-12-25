defmodule Valimc.World.Scoreboard do
  @moduledoc """
  The world's scoreboard (VMC-052b): one owner of one `Scoreboard.Board`,
  shared by every dimension.

  Commands change it with `run/2`, one call per operation; play casts batches
  through `Scoreboard.Feed`. The owner applies a change, publishes the rows it
  touched in one insert, then broadcasts its packets as one `{:scoreboard,
  version, packets}` event. Everything else reads the published rows and
  never calls the owner, except a joining connection (`join/0`), whose
  snapshot must know which broadcasts it already holds.

  The table belongs to the owner's supervisor: an owner that crashes starts
  again from what it published last. The world's `scoreboard.dat`
  (`Scoreboard.Saved`) is written by a task a second after a change, and no
  more than a twentieth of the time when it takes long, and at shutdown.
  """

  # Erlang loses messages otherwise (docs/architecture.md, Processes that wait).
  @compile :no_recv_opt
  use GenServer
  alias Valimc.World.Scoreboard.{Board, Criteria, Saved}

  @write_after 1_000

  # ---- reads ----

  @doc "The objective `name`, or nil."
  def objective(name), do: read({:objective, name})

  @doc "Every objective, by name."
  def objectives, do: select(:objective) |> Enum.sort() |> Enum.map(&elem(&1, 1))

  @doc "The scores of holder `name` by objective name; nil when the board does not know it."
  def scores(name), do: read({:score, name})

  @doc "A holder's score in an objective, or nil."
  def score(name, objective), do: (scores(name) || %{})[objective]

  @doc "Every holder with scores (`getTrackedPlayers`)."
  def holders, do: select(:score) |> Enum.map(&elem(&1, 0)) |> Enum.sort()

  @doc "The name of the objective a display slot shows, or nil."
  def displayed(slot), do: read({:display, slot})

  @doc "The team `name`, or nil."
  def team(name), do: read({:team, name})

  @doc "Every team, by name."
  def teams, do: select(:team) |> Enum.sort() |> Enum.map(&elem(&1, 1))

  @doc "The members of a team."
  def members(team), do: for({member, ^team} <- select(:member), do: member) |> Enum.sort()

  @doc "Every `{member, team name}`."
  def memberships, do: select(:member)

  @doc "The team the member `name` is on (a player's name, an entity's UUID), or nil."
  def team_of(name) do
    case read({:member, name}) do
      nil -> nil
      team -> team(team)
    end
  end

  @doc "Whether there is any objective, so that play may have something to count."
  def counting?, do: read(:counting) == true

  @doc "Whether an objective has this criterion."
  def counts?(criterion), do: member?({:criterion, criterion})

  @doc "The statistics objectives count: criterion by key (`Valimc.Protocol.Statistics`)."
  def statistics, do: read(:statistics) || %{}

  @doc "Whether the board holds scores or a team for `name`."
  def knows?(name), do: member?({:score, name}) or member?({:member, name})

  @doc "Whether the board holds any score or team member."
  def used?, do: member?(:used)

  @doc "The number of the last change to the teams or their members; 0 without teams."
  def teams_version, do: read(:teams_version) || 0

  defp read(key) do
    case :ets.lookup(__MODULE__, key) do
      [{_, value}] -> value
      [] -> nil
    end
  rescue
    # Tools without a world have no scoreboard.
    ArgumentError -> nil
  end

  defp member?(key) do
    :ets.member(__MODULE__, key)
  rescue
    ArgumentError -> false
  end

  defp select(kind) do
    :ets.select(__MODULE__, [{{{kind, :"$1"}, :"$2"}, [], [{{:"$1", :"$2"}}]}])
  rescue
    ArgumentError -> []
  end

  # ---- changes ----

  @doc "Run the `Board` operation `name` with `arguments` after the board: its result."
  def run(server \\ __MODULE__, name, arguments),
    do: GenServer.call(server, {:run, name, arguments})

  @doc "The board and its version, for a joining connection."
  def join(server \\ __MODULE__) do
    GenServer.call(server, :board)
  catch
    :exit, _ -> {0, %Board{}}
  end

  @doc """
  Changes from play, one cast. The owner clears `gate` (an `:atomics`) when
  it has applied them, which lets the sender send its next batch.
  """
  def play(changes, places, gate),
    do: GenServer.cast(__MODULE__, {:play, changes, places, gate})

  # ---- owner ----

  @doc "Options: `:dir` (the world's directory), `:name`, and `:broadcast` (tests, oracles)."
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)

    # Made by the supervisor, whose table outlives an owner.
    if :ets.whereis(name) == :undefined,
      do: :ets.new(name, [:named_table, :public, :set, read_concurrency: true])

    GenServer.start_link(__MODULE__, Keyword.put(opts, :name, name), name: name)
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    base = Keyword.get(opts, :dir, Valimc.config(:world_path))
    table = Keyword.fetch!(opts, :name)

    state = %{
      table: table,
      path: if(base, do: Saved.path(base)),
      broadcast: Keyword.get(opts, :broadcast, &Valimc.Player.PlayerList.broadcast/1),
      board: nil,
      version: 0,
      dirty: false,
      timer: nil,
      writer: nil,
      write_after: @write_after
    }

    case :ets.lookup(table, :version) do
      [{_, version}] ->
        {:ok, schedule_write(%{state | board: published(table), version: version, dirty: true})}

      [] ->
        case if(state.path, do: Saved.read(state.path), else: {:ok, %Board{}}) do
          {:ok, board} -> {:ok, publish(%{state | board: board}, whole(board))}
          {:error, reason} -> {:stop, {:scoreboard_unavailable, reason}}
        end
    end
  end

  @impl true
  def handle_call({:run, name, arguments}, _from, state) do
    {result, board} = apply(Board, name, [state.board | arguments])
    {:reply, result, changed(state, board)}
  end

  def handle_call(:board, _from, state), do: {:reply, {state.version, state.board}, state}

  @impl true
  def handle_cast({:play, changes, places, gate}, state) do
    {_, board} = Board.play(state.board, changes)
    {_, board} = Board.place(board, places)
    state = changed(state, board)
    :atomics.put(gate, 1, 0)
    {:noreply, state}
  end

  @impl true
  def handle_info(:write, state), do: {:noreply, write(%{state | timer: nil})}

  # The task's result is how long it took; one that failed is tried again.
  def handle_info({ref, milliseconds}, %{writer: ref} = state) do
    Process.demonitor(ref, [:flush])
    after_ms = max(@write_after, milliseconds * 20)
    {:noreply, schedule_write(%{state | writer: nil, write_after: after_ms})}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{writer: ref} = state),
    do: {:noreply, schedule_write(%{state | writer: nil, dirty: true})}

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    # The writer's file must not replace the last one.
    failed =
      if ref = state.writer do
        receive do
          {^ref, _} -> false
          {:DOWN, ^ref, :process, _, _} -> true
        after
          5_000 -> true
        end
      end

    if state.path && (state.dirty or failed), do: Saved.write(state.path, state.board)
    :ok
  end

  # Publish what an operation changed, then send its packets.
  defp changed(state, board) do
    {packets, touched, board} = Board.take(board)

    if MapSet.size(touched) == 0 and packets == [] do
      %{state | board: board}
    else
      state = publish(%{state | board: board, version: state.version + 1}, touched)
      if packets != [], do: state.broadcast.({:scoreboard, state.version, packets})
      schedule_write(%{state | dirty: true})
    end
  end

  # A loaded board: every row is new.
  defp whole(board) do
    for {kind, rows} <- [
          objective: board.objectives,
          score: board.scores,
          display: board.display,
          team: board.teams,
          member: board.members
        ],
        {key, _} <- rows,
        into: MapSet.new(),
        do: {kind, key}
  end

  defp publish(%{board: board, table: table} = state, touched) do
    {gone, rows} =
      Enum.reduce(touched, {[], []}, fn {kind, key} = row, {gone, rows} ->
        case Map.fetch(rows(board, kind), key) do
          {:ok, value} -> {gone, [{row, value} | rows]}
          :error -> {[row | gone], rows}
        end
      end)

    kinds = MapSet.new(touched, &elem(&1, 0))

    {old_criteria, criteria} =
      if :objective in kinds do
        old = :ets.select(table, [{{{:criterion, :"$1"}, :_}, [], [:"$1"]}])
        new = board.objectives |> Map.values() |> Enum.map(& &1.criteria) |> Enum.uniq()

        statistics =
          for c <- new, key = Criteria.statistic_key(c), into: %{}, do: {key, c}

        {for(c <- old -- new, do: {:criterion, c}),
         [{:counting, new != []}, {:statistics, statistics}] ++
           for(c <- new, do: {{:criterion, c}, true})}
      else
        {[], []}
      end

    teams =
      cond do
        board.teams == %{} -> [teams_version: 0]
        :team in kinds or :member in kinds -> [teams_version: state.version + 1]
        true -> []
      end

    used = board.scores != %{} or board.members != %{}
    if not used, do: :ets.delete(table, :used)

    # One insert of a list is atomic: a reader sees a change whole.
    :ets.insert(
      table,
      [{:version, state.version}] ++
        if(used, do: [used: true], else: []) ++ teams ++ criteria ++ rows
    )

    Enum.each(gone ++ old_criteria, &:ets.delete(table, &1))
    state
  end

  defp rows(board, :objective), do: board.objectives
  defp rows(board, :score), do: board.scores
  defp rows(board, :display), do: board.display
  defp rows(board, :team), do: board.teams
  defp rows(board, :member), do: board.members

  # The board of the published rows.
  defp published(table) do
    kind = fn kind -> :ets.select(table, [{{{kind, :"$1"}, :"$2"}, [], [{{:"$1", :"$2"}}]}]) end

    %Board{
      objectives: Map.new(kind.(:objective)),
      scores: Map.new(kind.(:score)),
      display: Map.new(kind.(:display)),
      teams: Map.new(kind.(:team)),
      members: Map.new(kind.(:member))
    }
  end

  defp schedule_write(%{path: nil} = state), do: %{state | dirty: false}

  defp schedule_write(%{dirty: true, timer: nil, writer: nil} = state),
    do: %{state | timer: Process.send_after(self(), :write, state.write_after)}

  defp schedule_write(state), do: state

  defp write(%{dirty: true, writer: nil} = state) do
    %{path: path, board: board} = state

    task =
      Task.Supervisor.async_nolink(Valimc.TransferWorkers, fn ->
        {microseconds, :ok} = :timer.tc(fn -> Saved.write(path, board) end)
        div(microseconds, 1_000)
      end)

    %{state | writer: task.ref, dirty: false}
  end

  defp write(state), do: state
end
