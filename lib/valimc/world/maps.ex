defmodule Valimc.World.Maps do
  @moduledoc """
  The world's maps (VMC-051d): what `Valimc.World.Maps.MapData` holds, shared by
  players and frames in any group.

  A map has one owner, the shard its id falls to (`MapShard`): as many shards
  as schedulers, no process per map. What a map is (scale, lock, dimension,
  centre) is published as a row and never changes for an id (only whether it
  is `crowded` with marks does), so readers rarely call. A session writes one
  row per map its player carries each tick and tells the shard only when it
  starts (`carry/4`); the shard reads the rows when it ticks.

  A connection does the same for the maps in the item frames it sees
  (`watch/3`), but only when those change (VMC-051d3). Which frames hold a map
  its shard hears from the groups that own them (`framed/4`, `unframed/3`).

  Making a map takes its id from a counter (`MapIds`) and casts the data to
  its shard, so no group waits for one.
  """
  @behaviour Valimc.Menus.MapItems
  use Supervisor
  alias Valimc.Menus.MapItems
  alias Valimc.World.Maps.{Explorer, MapData, MapFiles, MapHolders, MapIds, MapShard}

  @headers Module.concat(__MODULE__, Headers)
  @carriers Module.concat(__MODULE__, Carriers)
  @watchers Module.concat(__MODULE__, Watchers)

  def start_link(opts \\ []), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    for table <- [@headers, @carriers, @watchers], :ets.whereis(table) == :undefined do
      concurrency = [read_concurrency: true, write_concurrency: :auto]
      :ets.new(table, [:named_table, :public, :set | concurrency])
    end

    MapItems.install!(__MODULE__)
    count = max(System.schedulers_online(), 1)
    :persistent_term.put({__MODULE__, :shards}, count)
    dir = MapFiles.dir(Keyword.get(opts, :dir, Valimc.config(:world_path)))

    shards =
      for index <- 0..(count - 1),
          do: Supervisor.child_spec({MapShard, index: index, dir: dir}, id: index)

    Supervisor.init([{MapIds, dir: dir}, {Explorer, dir: dir} | shards], strategy: :one_for_one)
  end

  @doc "The name of shard `index`."
  def shard(index), do: Module.concat(MapShard, "N#{index}")

  defp owner(id), do: shard(Integer.mod(id, count()))
  defp count, do: :persistent_term.get({__MODULE__, :shards})

  @doc "A new map with `data`: its id."
  def create(%MapData{} = data) do
    id = MapIds.next()
    put(id, data)
    id
  end

  @doc "The map `id` becomes `data`."
  def put(id, data), do: GenServer.cast(owner(id), {:new, id, data})

  @doc "The map `id` gets `colours` where nobody has drawn yet."
  def paint(id, colours), do: GenServer.cast(owner(id), {:paint, id, colours})

  @impl MapItems
  @doc "What the map `id` is (`MapData.header/1`), or nil for one that does not exist."
  def header(id) do
    case :ets.lookup(@headers, id) do
      [{_, header}] -> header
      [] -> GenServer.call(owner(id), {:header, id}, :infinity)
    end
  end

  @impl MapItems
  # A larger map starts blank: what is published of the old one says it all.
  def scale(id), do: with(%{} = header <- header(id), do: create(MapData.scaled(header)))

  @impl MapItems
  # The copy's first carrier must find it, so its colours are fetched here.
  def lock(id), do: with(%MapData{} = data <- data(id), do: create(MapData.locked(data)))

  @doc "The map `id` itself, from its owner, or nil."
  def data(id), do: GenServer.call(owner(id), {:data, id}, :infinity)

  @doc "Every change so far is on disk (`/save-all flush`, tests)."
  def flush do
    for index <- 0..(count() - 1), do: :ok = GenServer.call(shard(index), :flush, :infinity)
    :ok
  end

  ## Carriers

  @doc """
  The player `uuid` carries the map `id` this tick, as `row` says: what
  `Valimc.World.Maps.MapHolders.tick/4` reads, the `connection` and its
  compression `threshold`. `new` when it did not the tick before.
  """
  def carry(id, uuid, row, new) do
    :ets.insert(@carriers, {{id, uuid}, row})
    if new, do: GenServer.cast(owner(id), {:join, id, uuid})
    :ok
  end

  @doc "The player `uuid` no longer carries the map `id`."
  def leave(id, uuid) do
    :ets.delete(@carriers, {id, uuid})
    :ok
  end

  @doc "What a connection that sees no framed map holds (`watch/3`)."
  def unwatched, do: {%{}, %{}}

  @doc """
  The connection that calls sees the item frames `framed` (`entity id => {map
  id, marks}`, `Valimc.Entity.Observer`); `watched` is what it saw before.
  """
  def watch({framed, _} = watched, framed, _state), do: watched

  def watch({_, before}, framed, %{player: %{uuid: uuid}, threshold: threshold}) do
    rows =
      for {entity, {id, marks}} <- framed, reduce: %{} do
        rows ->
          new = %{frames: [entity], marks: marks, connection: self(), threshold: threshold}

          Map.update(rows, id, new, fn row ->
            %{row | frames: [entity | row.frames], marks: Enum.uniq(row.marks ++ marks)}
          end)
      end

    for {id, row} <- rows, before[id] != row do
      :ets.insert(@watchers, {{id, uuid}, row})
      if not is_map_key(before, id), do: GenServer.cast(owner(id), {:join, id, uuid})
    end

    for {id, _} <- before, not is_map_key(rows, id) do
      :ets.delete(@watchers, {id, uuid})
      GenServer.cast(owner(id), {:wake, id})
    end

    {framed, rows}
  end

  @doc false
  # What `MapHolders.tick/4` reads of who carries the map, sees it or both.
  def row(id, uuid) do
    case {lookup(@carriers, {id, uuid}), lookup(@watchers, {id, uuid})} do
      {row, nil} -> row
      {nil, seen} -> MapHolders.watcher(seen)
      {row, seen} -> %{row | frames: seen.frames, marks: Enum.uniq(row.marks ++ seen.marks)}
    end
  end

  defp lookup(table, key) do
    case :ets.lookup(table, key) do
      [{_, row}] -> row
      [] -> nil
    end
  end

  @doc false
  def gone(id, uuid, connection) do
    # A player already back has written a row of their own.
    for table <- [@carriers, @watchers],
        %{connection: ^connection} <- [lookup(table, {id, uuid})],
        do: :ets.delete(table, {id, uuid})

    :ok
  end

  @doc false
  def carriers(index) do
    for table <- [@carriers, @watchers],
        key = {id, _} <- :ets.select(table, [{{:"$1", :_}, [], [:"$1"]}]),
        Integer.mod(id, count()) == index,
        uniq: true,
        do: key
  end

  ## Frames and banners

  @doc "The frame `entity` in `cell`, turned by `rotation` degrees, holds the map `id`."
  def framed(id, cell, rotation, entity),
    do: GenServer.cast(owner(id), {:framed, id, cell, rotation, entity})

  @doc "The frame `entity` in `cell` no longer does."
  def unframed(id, cell, entity), do: GenServer.cast(owner(id), {:unframed, id, cell, entity})

  @doc """
  The banner `{colour, name}` at `position` goes on the map `id`, or comes off
  when it is there (`toggleBanner`): false for one the map does not reach or has
  no room for. A map that does not exist takes it as vanilla's does.
  """
  def toggle_banner(id, {x, _, z} = position, banner) do
    case header(id) do
      nil ->
        true

      %{crowded: crowded} = header ->
        inside = MapData.inside?(header, {x + 0.5, z + 0.5})
        if inside, do: GenServer.cast(owner(id), {:toggle_banner, id, position, banner})
        inside and not crowded
    end
  end

  @doc false
  def publish(id, header), do: :ets.insert(@headers, {id, header})
  @doc false
  def unpublish(id), do: :ets.delete(@headers, id)
end
