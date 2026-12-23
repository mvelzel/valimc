defmodule Valimc.World.Maps.MapShard do
  @moduledoc """
  The owner of a share of the world's maps (VMC-051d1): those whose id has
  its remainder. It ticks only while someone looks at one of them, reads what
  they carry from their sessions' rows (`Valimc.World.Maps.carry/3`) and sends
  each connection its packets itself.

  A map is read from disk when it is first asked for and forgotten a minute
  after its last use. Changed maps are written together by a task, some
  seconds after the first change, and by the owner at shutdown: a crash loses
  those seconds of drawing, which the next walk draws again.
  """
  use GenServer
  alias Valimc.Native
  alias Valimc.Protocol.Packets
  alias Valimc.World.{Dimension, GameTick, TickRate, View}
  alias Valimc.World.Maps
  alias Valimc.World.Maps.{MapData, MapFiles, MapHolders}

  @write_after 10_000
  @forget_after 60_000

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Maps.shard(opts[:index]))

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    state = %{
      dir: opts[:dir],
      maps: %{},
      # When each map was last of use, for forgetting it.
      used: %{},
      watched: %{},
      dirty: MapSet.new(),
      writer: nil,
      write_timer: nil,
      forget_timer: nil,
      tick_at: nil
    }

    # An owner that starts again finds who carries its maps.
    {:ok, Enum.reduce(Maps.carriers(opts[:index]), state, &join(&2, &1))}
  end

  @impl true
  def handle_call({:header, id}, _from, state) do
    {map, state} = fetch(state, id)
    {:reply, map && MapData.header(map.data), state}
  end

  def handle_call({:data, id}, _from, state) do
    {map, state} = fetch(state, id)
    {:reply, map && map.data, state}
  end

  # What was cast before is done, and on disk.
  def handle_call(:flush, _from, state), do: {:reply, :ok, write_now(state)}

  @impl true
  def handle_cast({:new, id, data}, state), do: {:noreply, new(state, id, data)}

  def handle_cast({:join, id, uuid}, state), do: {:noreply, join(state, {id, uuid})}

  @impl true
  def handle_info(:tick, state), do: {:noreply, tick(state)}

  def handle_info(:write, %{writer: nil, dirty: dirty, dir: dir} = state) do
    changed = for id <- dirty, do: {id, state.maps[id].data}
    task = Task.Supervisor.async_nolink(Valimc.TransferWorkers, fn -> write(dir, changed) end)
    {:noreply, %{state | write_timer: nil, dirty: MapSet.new(), writer: {task.ref, dirty}}}
  end

  def handle_info(:write, state), do: {:noreply, %{state | write_timer: nil}}

  def handle_info({ref, :ok}, %{writer: {ref, _}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, schedule_write(%{state | writer: nil})}
  end

  # A write that failed is tried again with the next.
  def handle_info({:DOWN, ref, :process, _, _}, %{writer: {ref, ids}} = state),
    do: {:noreply, schedule_write(%{state | writer: nil, dirty: MapSet.union(state.dirty, ids)})}

  # A connection that ended without its session's leave.
  def handle_info({:DOWN, ref, :process, pid, _}, state) do
    case Map.pop(state.watched, ref) do
      {nil, _} ->
        {:noreply, state}

      {{id, uuid}, watched} ->
        Maps.gone(id, uuid, pid)
        {:noreply, %{state | watched: watched}}
    end
  end

  def handle_info(:forget, state), do: {:noreply, forget(%{state | forget_timer: nil})}
  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    write_now(state)
    :ok
  end

  ## Maps

  # A map from memory or disk: `{map or nil, state}`.
  defp fetch(state, id) do
    case state.maps do
      %{^id => map} ->
        {map, use_map(state, id)}

      _ ->
        case MapFiles.read(state.dir, id) do
          {:ok, data} ->
            state = install(state, id, data)
            {state.maps[id], state}

          :none ->
            {nil, state}

          {:error, reason} ->
            Valimc.Data.LogLimit.warning(:unreadable_map, fn ->
              "Map #{id} does not read: #{inspect(reason)}"
            end)

            {nil, state}
        end
    end
  end

  defp install(state, id, data) do
    Maps.publish(id, MapData.header(data))
    use_map(%{state | maps: Map.put(state.maps, id, %MapHolders{id: id, data: data})}, id)
  end

  defp new(state, id, data), do: state |> install(id, data) |> changed(id)

  defp use_map(state, id) do
    state = %{state | used: Map.put(state.used, id, now())}

    if state.forget_timer,
      do: state,
      else: %{state | forget_timer: Process.send_after(self(), :forget, @forget_after)}
  end

  defp forget(state) do
    before = now() - @forget_after

    idle =
      for {id, at} <- state.used,
          at <= before,
          state.maps[id].holders == [],
          id not in state.dirty,
          state.writer == nil or id not in elem(state.writer, 1),
          do: id

    Enum.each(idle, &Maps.unpublish/1)
    state = %{state | maps: Map.drop(state.maps, idle), used: Map.drop(state.used, idle)}

    if state.maps == %{},
      do: state,
      else: %{state | forget_timer: Process.send_after(self(), :forget, @forget_after)}
  end

  defp join(state, {id, uuid}) do
    case {Maps.row(id, uuid), fetch(state, id)} do
      {%{connection: connection}, {%MapHolders{} = map, state}} ->
        state = put_in(state.maps[id], MapHolders.join(map, uuid))
        ref = Process.monitor(connection)
        schedule_tick(%{state | watched: Map.put(state.watched, ref, {id, uuid})})

      {_, {_, state}} ->
        state
    end
  end

  ## Ticks

  defp schedule_tick(%{tick_at: nil} = state) do
    at = now() + interval()
    Process.send_after(self(), :tick, ceil(at), abs: true)
    %{state | tick_at: at}
  end

  defp schedule_tick(state), do: state

  # Players tick at the game's rate; while it sprints, at the ordinary one.
  defp interval do
    case TickRate.interval() do
      interval when interval > 0 -> interval
      _ -> 50
    end
  end

  defp tick(state) do
    time = GameTick.current()

    {held, state} =
      for {id, %{holders: [_ | _] = holders} = map} <- state.maps, reduce: {false, state} do
        {held, state} ->
          rows =
            for %{uuid: uuid} <- holders,
                row = Maps.row(id, uuid),
                into: %{},
                do: {uuid, row}

          {next, packets} = MapHolders.tick(map, rows, time, &draw/3)
          send_packets(packets, rows)
          state = put_in(state.maps[id], next)
          state = if saved(next.data) == saved(map.data), do: state, else: changed(state, id)
          state = if next.holders == [], do: use_map(state, id), else: state
          {held or next.holders != [], unwatch(state, id, next.holders)}
      end

    if held do
      at = max(state.tick_at + interval(), now() + 1)
      Process.send_after(self(), :tick, ceil(at), abs: true)
      %{state | tick_at: at}
    else
      %{state | tick_at: nil}
    end
  end

  defp saved(data), do: {data.colours, data.banners, data.frames}

  defp unwatch(state, id, holders) do
    if map_size(state.watched) == 0 do
      state
    else
      {gone, watched} =
        Enum.split_with(state.watched, fn {_, {map, uuid}} ->
          map == id and not Enum.any?(holders, &(&1.uuid == uuid))
        end)

      Enum.each(gone, fn {ref, _} -> Process.demonitor(ref, [:flush]) end)
      %{state | watched: Map.new(watched)}
    end
  end

  defp send_packets(packets, rows) do
    packets
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.each(fn {uuid, packets} ->
      %{connection: connection, threshold: threshold} = rows[uuid]
      frames = Enum.map(packets, &Packets.frame(&1, threshold))
      send(connection, {:player_out, [{:frames, frames}]})
    end)
  end

  # One step of a hand that holds the map (`MapItem.update`).
  defp draw(data, %{at: {x, z}}, step) do
    {:ok, dimension} = Dimension.parse(data.dimension)
    facts = Dimension.facts(dimension)
    {min_y, _} = Dimension.bounds(dimension)
    chunks = chunks(data, {x, z}, facts.ceiling)
    view = View.load_chunks(View.new(dimension), chunks)
    snapshots = for {_, s} <- view.chunks, s != :unavailable, do: s
    scale = Bitwise.bsl(1, data.scale)

    holder =
      {data.x, data.z, scale, floor(x - data.x), floor(z - data.z), step, facts.ceiling, min_y}

    {:ok, {changed, _}} = Native.map_draw(data.colours, snapshots, holder, [])

    case changed do
      nil -> {data, nil}
      {colours, rectangle} -> {%{data | colours: colours}, rectangle}
    end
  end

  # The chunks of the map within the player's reach (128 blocks, half under a
  # ceiling), with the row north of it that shades the first.
  defp chunks(data, {x, z}, ceiling) do
    reach = if ceiling, do: 64, else: 128
    scale = Bitwise.bsl(1, data.scale)
    half = 64 * scale

    span = fn at, centre, before ->
      from = max(floor(at) - reach, centre - half) - before
      to = min(floor(at) + reach, centre + half - 1)
      Bitwise.bsr(from - scale, 4)..Bitwise.bsr(to + scale, 4)//1
    end

    for cx <- span.(x, data.x, 0), cz <- span.(z, data.z, scale), do: {cx, cz}
  end

  ## Disk

  defp changed(%{dir: nil} = state, _id), do: state
  defp changed(state, id), do: schedule_write(%{state | dirty: MapSet.put(state.dirty, id)})

  defp schedule_write(%{write_timer: nil, writer: nil} = state) do
    if MapSet.size(state.dirty) == 0,
      do: state,
      else: %{state | write_timer: Process.send_after(self(), :write, @write_after)}
  end

  defp schedule_write(state), do: state

  defp write(dir, changed) do
    for {id, data} <- changed, do: :ok = MapFiles.write(dir, id, data)
    :ok
  end

  defp write_now(state) do
    # The task's file must not replace the last one.
    unwritten =
      with {ref, ids} <- state.writer do
        receive do
          {^ref, :ok} -> MapSet.new()
          {:DOWN, ^ref, :process, _, _} -> ids
        after
          5_000 -> ids
        end
      else
        nil -> MapSet.new()
      end

    ids = MapSet.union(state.dirty, unwritten)
    write(state.dir, for(id <- ids, do: {id, state.maps[id].data}))
    %{state | writer: nil, dirty: MapSet.new()}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
