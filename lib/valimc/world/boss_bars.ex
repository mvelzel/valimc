defmodule Valimc.World.BossBars do
  @moduledoc """
  The boss bars commands make (`CustomBossEvents`, VMC-053q3), one owner for
  the world.

  Commands read the published rows of a table; only the owner changes them.
  It also sends every packet of a bar itself, to the players the bar names
  that have joined (`join/2`), so a client learns of a bar before anything
  that happens to it. A bar keeps its players while they are away.

  The table belongs to the owner's supervisor, as the scoreboard's does. The
  bars are saved in vanilla's own form (`custom_boss_events.dat`), so an import
  and an export copy the file.
  """
  use GenServer
  alias Valimc.Data.NBT
  alias Valimc.Player.PlayerList
  alias Valimc.Storage.{DataFix, DurableFile, Schema}
  alias Valimc.World.BossBars.Bar
  alias Valimc.World.DelayedWrite

  @file_name "custom_boss_events.dat"
  @vanilla "data/minecraft/custom_boss_events.dat"

  # ---- reads ----

  @doc "The bar `id`, or nil."
  def get(id) do
    case :ets.lookup(__MODULE__, id) do
      [{_, bar}] -> bar
      [] -> nil
    end
  end

  @doc "Every bar, by id."
  def all, do: __MODULE__ |> :ets.tab2list() |> Enum.sort() |> Enum.map(&elem(&1, 1))

  @doc "Every bar's id."
  def ids, do: Enum.map(all(), & &1.id)

  # ---- changes ----

  @doc "Makes the bar `id`: `{:ok, bar}`, or `:exists`."
  def create(id, name), do: GenServer.call(__MODULE__, {:create, id, name})

  @doc "Takes the bar `id` away: `{:ok, bar}`, or `:unknown`."
  def remove(id), do: GenServer.call(__MODULE__, {:remove, id})

  @doc "Sets one field of the bar `id`: `{:ok, bar}`, `:unchanged` or `:unknown`."
  def set(id, field, value)
      when field in [:name, :color, :overlay, :visible, :value, :max, :players],
      do: GenServer.call(__MODULE__, {:set, id, field, value})

  @doc "A player joined with the connection `pid`: it is shown the bars that name it."
  def join(uuid, pid), do: GenServer.cast(__MODULE__, {:join, uuid, pid})

  # ---- owner ----

  @doc "Options: `:dir` (the world's directory)."
  def start_link(opts \\ []) do
    if :ets.whereis(__MODULE__) == :undefined,
      do: :ets.new(__MODULE__, [:named_table, :public, :set, read_concurrency: true])

    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    base = Keyword.get(opts, :dir, Valimc.config(:world_path))
    path = base && path(base)
    write = path && fn _parts -> write(path, all()) end
    # The players that joined, by uuid, with their connection's monitor.
    state = %{online: %{}, writes: DelayedWrite.new(write)}

    # An owner that starts again shows its players what its predecessor published.
    with {:rows, []} <- {:rows, all()},
         {:ok, bars} <- if(path, do: read(path), else: {:ok, []}) do
      :ets.insert(__MODULE__, Enum.map(bars, &{&1.id, &1}))
      {:ok, state}
    else
      {:rows, _} ->
        online =
          for %{uuid: uuid, pid: pid} <- PlayerList.all(),
              into: %{},
              do: {uuid, {pid, Process.monitor(pid)}}

        {:ok, changed(%{state | online: online})}

      {:error, reason} ->
        {:stop, {:boss_bars_unavailable, reason}}
    end
  end

  @impl true
  def handle_call({:create, id, name}, _from, state) do
    if get(id) do
      {:reply, :exists, state}
    else
      bar = Bar.new(id, name)
      {:reply, {:ok, bar}, put(state, bar)}
    end
  end

  def handle_call({:remove, id}, _from, state) do
    case get(id) do
      nil ->
        {:reply, :unknown, state}

      bar ->
        if bar.visible, do: send_all(state, bar.players, [Bar.remove(bar)])
        :ets.delete(__MODULE__, id)
        {:reply, {:ok, bar}, changed(state)}
    end
  end

  def handle_call({:set, id, field, value}, _from, state) do
    case get(id) do
      nil ->
        {:reply, :unknown, state}

      %{^field => ^value} ->
        {:reply, :unchanged, state}

      bar ->
        new = Map.replace!(bar, field, value)
        show(state, bar, new)
        {:reply, {:ok, new}, put(state, new)}
    end
  end

  @impl true
  def handle_cast({:join, uuid, pid}, state) do
    state = left(state, uuid)

    packets =
      for %{visible: true} = bar <- all(), MapSet.member?(bar.players, uuid), do: Bar.add(bar)

    state = %{state | online: Map.put(state.online, uuid, {pid, Process.monitor(pid)})}
    send_all(state, [uuid], packets)
    {:noreply, state}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, pid, _} = message, state) do
    case Enum.find(state.online, &match?({_, {^pid, ^ref}}, &1)) do
      {uuid, _} -> {:noreply, %{state | online: Map.delete(state.online, uuid)}}
      nil -> written(state, message)
    end
  end

  def handle_info(message, state), do: written(state, message)

  @impl true
  def terminate(_reason, state), do: DelayedWrite.flush(state.writes)

  defp written(state, message),
    do: {:noreply, %{state | writes: DelayedWrite.handle(state.writes, message)}}

  defp left(state, uuid) do
    with {_, ref} <- state.online[uuid], do: Process.demonitor(ref, [:flush])
    %{state | online: Map.delete(state.online, uuid)}
  end

  defp put(state, bar) do
    :ets.insert(__MODULE__, {bar.id, bar})
    changed(state)
  end

  defp changed(state), do: %{state | writes: DelayedWrite.changed(state.writes, [:bars])}

  # `ServerBossEvent`: who sees the bar is told what changed of it.
  defp show(state, old, new) do
    stay = MapSet.intersection(old.players, new.players)

    case {old.visible, new.visible} do
      {true, true} ->
        send_all(state, MapSet.difference(old.players, stay), [Bar.remove(new)])
        send_all(state, stay, Bar.updates(old, new))
        send_all(state, MapSet.difference(new.players, stay), [Bar.add(new)])

      {false, true} ->
        send_all(state, new.players, [Bar.add(new)])

      {true, false} ->
        send_all(state, old.players, [Bar.remove(old)])

      {false, false} ->
        :ok
    end
  end

  defp send_all(state, uuids, packets) do
    for uuid <- uuids,
        {pid, _} <- [state.online[uuid]],
        packet <- packets,
        do: PlayerList.deliver(pid, {:packet, packet})

    :ok
  end

  # ---- files ----

  @doc "The file in the ValiMC world at `base`."
  def path(base), do: Path.join(base, @file_name)

  @doc "The file's path in a vanilla world."
  def vanilla_path, do: @vanilla

  defp read(path) do
    case File.read(path) do
      {:error, :enoent} ->
        {:ok, []}

      {:error, reason} ->
        {:error, {path, reason}}

      {:ok, bytes} ->
        with {:ok, root} <- NBT.read_compressed(bytes, :gzip),
             {:ok, _} <- DataFix.readable(:data, root),
             {:compound, %{"data" => {:compound, bars}}} <- root,
             bars = for({id, tag} <- bars, do: Bar.from_nbt(id, tag)),
             false <- :error in bars do
          {:ok, Enum.map(bars, &elem(&1, 1))}
        else
          {:error, reason} -> {:error, {path, reason}}
          _ -> {:error, {path, :invalid_boss_bars}}
        end
    end
  end

  defp write(path, bars) do
    root =
      {:compound,
       %{
         "data" => {:compound, Map.new(bars, &{&1.id, Bar.to_nbt(&1)})},
         "DataVersion" => {:int, Schema.data_version()}
       }}

    DurableFile.write(path, NBT.write_compressed(root, :gzip))
  end

  @doc "Takes the bars of the vanilla world at `source` into the ValiMC world at `base`."
  def import_file(source, base), do: copy(Path.join(source, @vanilla), path(base))

  @doc "Writes the bars of the ValiMC world at `base` where vanilla keeps them in `destination`."
  def export_file(base, destination), do: copy(path(base), Path.join(destination, @vanilla))

  defp copy(from, to) do
    case read(from) do
      {:ok, []} ->
        :ok

      {:ok, bars} ->
        File.mkdir_p!(Path.dirname(to))
        write(to, bars)

      error ->
        error
    end
  end
end
