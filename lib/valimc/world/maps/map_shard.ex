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
  alias Valimc.World.{DelayedWrite, Dimension, GameTick, TickRate, View}
  alias Valimc.World.Maps
  alias Valimc.World.Maps.{Banners, MapData, MapFiles, MapHolders}

  @write_after 10_000
  @forget_after 60_000
  @ask_after 5_000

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
      # The connections of who looks at a map, monitored: `{id, uuid} => {pid, ref}`.
      watched: %{},
      # The task that asks what banners a map was drawn over are called (`{ref,
      # id}`), and when each map's were last asked for.
      asking: nil,
      asked: %{},
      writes: DelayedWrite.new(opts[:dir] && fn _ -> :ok end, @write_after),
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
  def handle_call(:flush, _from, state) do
    :ok = DelayedWrite.flush(writes(state))
    {:reply, :ok, %{state | writes: DelayedWrite.new(state.writes.write, @write_after)}}
  end

  @impl true
  def handle_cast({:new, id, data}, state), do: {:noreply, new(state, id, data)}

  def handle_cast({:join, id, uuid}, state), do: {:noreply, join(state, {id, uuid})}

  def handle_cast({:wake, id}, state) do
    state =
      case state.maps do
        %{^id => map} -> schedule_tick(put_in(state.maps[id], %{map | resting: false}))
        _ -> state
      end

    {:noreply, state}
  end

  def handle_cast({:framed, id, cell, rotation, entity}, state) do
    # A map that does not say where players are does not say where it hangs.
    framed =
      &if(&1.tracking, do: MapData.put_frame(&1, cell, rotation, entity, GameTick.current()))

    {:noreply, update(state, id, framed)}
  end

  def handle_cast({:paint, id, colours}, state),
    do: {:noreply, update(state, id, &MapData.paint(&1, colours))}

  def handle_cast({:unframed, id, cell, entity}, state),
    do: {:noreply, update(state, id, &MapData.drop_frame(&1, cell, entity))}

  def handle_cast({:toggle_banner, id, position, banner}, state),
    do: {:noreply, update(state, id, &MapData.toggle_banner(&1, position, banner))}

  @impl true
  def handle_info(:tick, state), do: {:noreply, tick(state)}

  def handle_info({:DOWN, ref, :process, _, _}, %{asking: {ref, _}} = state),
    do: {:noreply, %{state | asking: nil}}

  # A connection that ended without its session's leave.
  def handle_info({:DOWN, ref, :process, pid, _} = message, state) do
    case Enum.find(state.watched, &match?({_, {_, ^ref}}, &1)) do
      {{id, uuid} = key, _} ->
        Maps.gone(id, uuid, pid)
        handle_cast({:wake, id}, %{state | watched: Map.delete(state.watched, key)})

      nil ->
        {:noreply, %{state | writes: DelayedWrite.handle(writes(state), message)}}
    end
  end

  # What the banners asked about are called now; nil where the answer did not come.
  def handle_info({ref, names}, %{asking: {ref, id}} = state) do
    Process.demonitor(ref, [:flush])

    renamed = fn map ->
      for {position, name} <- names,
          {_, known} when known != name <- [map.banners[position]],
          reduce: map,
          do: (map -> MapData.drop_banner(map, position))
    end

    {:noreply, update(%{state | asking: nil}, id, renamed)}
  end

  def handle_info(:forget, state), do: {:noreply, forget(%{state | forget_timer: nil})}

  def handle_info(message, state),
    do: {:noreply, %{state | writes: DelayedWrite.handle(writes(state), message)}}

  @impl true
  def terminate(_reason, state), do: DelayedWrite.flush(writes(state))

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

  # The map `id` as `change` makes it (nil for no change).
  defp update(state, id, change) do
    with {%{data: before} = map, state} <- fetch(state, id),
         data when data not in [nil, before] <- change.(before) do
      state = put_in(state.maps[id], MapHolders.put(map, data))
      Maps.publish(id, MapData.header(data))
      state = if saved(data) == saved(before), do: state, else: changed(state, id)
      if map.holders == [], do: state, else: schedule_tick(state)
    else
      {nil, state} -> state
      _ -> elem(fetch(state, id), 1)
    end
  end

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
          not unwritten?(state.writes, id),
          do: id

    Enum.each(idle, &Maps.unpublish/1)

    state = %{
      state
      | maps: Map.drop(state.maps, idle),
        used: Map.drop(state.used, idle),
        asked: Map.drop(state.asked, idle)
    }

    if state.maps == %{},
      do: state,
      else: %{state | forget_timer: Process.send_after(self(), :forget, @forget_after)}
  end

  defp join(state, {id, uuid}) do
    case {Maps.row(id, uuid), fetch(state, id)} do
      {%{connection: connection}, {%MapHolders{} = map, state}} ->
        state = put_in(state.maps[id], MapHolders.join(map, uuid))
        schedule_tick(watch(state, {id, uuid}, connection))

      {_, {_, state}} ->
        state
    end
  end

  defp watch(state, key, connection) do
    case state.watched do
      %{^key => {^connection, _}} ->
        state

      watched ->
        with %{^key => {_, ref}} <- watched, do: Process.demonitor(ref, [:flush])
        %{state | watched: Map.put(watched, key, {connection, Process.monitor(connection)})}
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
      for {id, %{holders: [_ | _] = holders, resting: false} = map} <- state.maps,
          reduce: {false, state} do
        {held, state} ->
          rows =
            for %{uuid: uuid} <- holders,
                row = Maps.row(id, uuid),
                into: %{},
                do: {uuid, row}

          {next, packets} = MapHolders.tick(map, rows, time, &draw/3)
          send_packets(packets, rows)
          state = put_in(state.maps[id], next)
          drawn = Enum.any?(rows, fn {_, row} -> row.held > 0 end)
          state = if drawn, do: ask(state, id, next.data, now()), else: state
          state = if saved(next.data) == saved(map.data), do: state, else: changed(state, id)
          state = if next.holders == [], do: use_map(state, id), else: state
          {held or not next.resting, unwatch(state, id, holders, next.holders)}
      end

    if held do
      at = max(state.tick_at + interval(), now() + 1)
      Process.send_after(self(), :tick, ceil(at), abs: true)
      %{state | tick_at: at}
    else
      %{state | tick_at: nil}
    end
  end

  # What of a map is worth writing: a frame's entity id is new each time the
  # world starts.
  defp saved(data) do
    {data.colours, data.banners, Map.new(data.frames, fn {cell, {turn, _}} -> {cell, turn} end)}
  end

  defp unwatch(state, _id, before, now) when length(before) == length(now), do: state

  defp unwatch(state, id, before, now) do
    for %{uuid: uuid} <- before, not Enum.any?(now, &(&1.uuid == uuid)), reduce: state do
      state ->
        {watch, watched} = Map.pop(state.watched, {id, uuid})
        with {_, ref} <- watch, do: Process.demonitor(ref, [:flush])
        %{state | watched: watched}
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

    banners = Map.keys(data.banners)
    columns = for {x, _, z} <- banners, do: {x, z}
    {:ok, {changed, passed}} = Native.map_draw(data.colours, snapshots, holder, columns)
    data = Enum.reduce(passed, data, &check_banner(&2, view, Enum.at(banners, &1)))

    case changed do
      nil -> {data, nil}
      {colours, rectangle} -> {%{data | colours: colours}, rectangle}
    end
  end

  # `checkBanners`: a banner that is gone, or of another colour, comes off.
  defp check_banner(data, view, position) do
    {colour, _} = data.banners[position]

    if Banners.colour(View.block(view, position)) == colour,
      do: data,
      else: MapData.drop_banner(data, position)
  end

  # Its name is in its block entity, with the group that owns it: a task asks,
  # for one map at a time and for each now and then while it is drawn.
  defp ask(%{asking: nil} = state, id, %{banners: banners, locked: false} = data, now)
       when banners != %{} do
    if now - Map.get(state.asked, id, now - @ask_after) >= @ask_after do
      {:ok, dimension} = Dimension.parse(data.dimension)

      task =
        Task.Supervisor.async_nolink(Valimc.TransferWorkers, fn ->
          Banners.names(dimension, Map.keys(banners))
        end)

      %{state | asking: {task.ref, id}, asked: Map.put(state.asked, id, now)}
    else
      state
    end
  end

  defp ask(state, _id, _data, _now), do: state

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

  defp changed(state, id),
    do: %{state | writes: DelayedWrite.changed(state.writes, [id])}

  # The writes with the maps they are about as they are now.
  defp writes(%{writes: %{write: nil} = writes}), do: writes

  defp writes(%{writes: writes, dir: dir, maps: maps}) do
    maps = Map.take(maps, Enum.filter(Map.keys(maps), &unwritten?(writes, &1)))
    %{writes | write: &write(dir, maps, &1)}
  end

  defp unwritten?(%{dirty: dirty, writer: writer}, id),
    do: MapSet.member?(dirty, id) or (writer != nil and MapSet.member?(elem(writer, 1), id))

  defp write(dir, maps, ids) do
    for id <- ids, do: :ok = MapFiles.write(dir, id, maps[id].data)
    :ok
  end

  defp now, do: System.monotonic_time(:millisecond)
end
