defmodule Valimc.World.Maps do
  @moduledoc """
  The world's maps (VMC-051d): what `Valimc.World.Maps.MapData` holds, shared by
  players and frames in any group.

  A map has one owner, the shard its id falls to (`MapShard`): as many shards
  as schedulers, no process per map. What a map is (scale, lock, dimension,
  centre) is published as a row and never changes for an id, so readers rarely
  call. A session writes one row per map its player carries each tick and
  tells the shard only when it starts (`carry/3`); the shard reads the rows
  when it ticks.

  Making a map takes its id from a counter (`MapIds`) and casts the data to
  its shard, so no group waits for one.
  """
  @behaviour Valimc.Menus.MapItems
  use Supervisor
  alias Valimc.Menus.MapItems
  alias Valimc.World.Maps.{MapData, MapFiles, MapIds, MapShard}

  @headers Module.concat(__MODULE__, Headers)
  @carriers Module.concat(__MODULE__, Carriers)

  def start_link(opts \\ []), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    for table <- [@headers, @carriers], :ets.whereis(table) == :undefined do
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

    Supervisor.init([{MapIds, dir: dir} | shards], strategy: :one_for_one)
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

  @doc false
  def row(id, uuid) do
    case :ets.lookup(@carriers, {id, uuid}) do
      [{_, row}] -> row
      [] -> nil
    end
  end

  @doc false
  def gone(id, uuid, connection) do
    # A player already back has written a row of their own.
    with %{connection: ^connection} <- row(id, uuid), do: leave(id, uuid)
    :ok
  end

  @doc false
  def carriers(index) do
    for key = {id, _} <- :ets.select(@carriers, [{{:"$1", :_}, [], [:"$1"]}]),
        Integer.mod(id, count()) == index,
        do: key
  end

  @doc false
  def publish(id, header), do: :ets.insert(@headers, {id, header})
  @doc false
  def unpublish(id), do: :ets.delete(@headers, id)
end
