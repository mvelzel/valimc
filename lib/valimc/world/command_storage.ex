defmodule Valimc.World.CommandStorage do
  @moduledoc """
  The world's command storages (`CommandStorage`, VMC-053q1): a compound per
  identifier, for `/data … storage` and what reads one.

  Commands read the published rows of a table. Only the owner changes them,
  and it runs each change itself (`change/2`), so that two commands which read
  a storage, change it and put it back never lose one another's work. The table
  belongs to the owner's supervisor, as the scoreboard's does.

  A namespace is one file, in vanilla's own form
  (`{data: {contents: {path: {…}}}, DataVersion}`), so an import and an export
  copy it. A task writes the changed ones a second after a change, and the
  owner itself at shutdown.
  """
  use GenServer
  alias Valimc.Data.NBT
  alias Valimc.Storage.{DataFix, DurableFile, Schema}

  @write_after 1_000

  @doc "The compound under `id`; an empty one when there is none."
  def get(id) do
    case :ets.lookup(__MODULE__, id) do
      [{_, tag}] -> tag
      [] -> {:compound, %{}}
    end
  end

  @doc "Every identifier with data."
  def ids, do: :ets.select(__MODULE__, [{{:"$1", :_}, [], [:"$1"]}]) |> Enum.sort()

  @doc """
  Runs `fun` on the compound under `id` in the owner: it returns `{reply,
  compound}`. An empty compound removes the storage.
  """
  def change(id, fun) do
    case GenServer.call(__MODULE__, {:change, id, fun}, :infinity) do
      {:ok, reply} -> reply
      {:failed, kind, reason, stack} -> :erlang.raise(kind, reason, stack)
    end
  end

  def start_link(opts \\ []) do
    if :ets.whereis(__MODULE__) == :undefined,
      do: :ets.new(__MODULE__, [:named_table, :public, :set, read_concurrency: true])

    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    base = Keyword.get(opts, :dir, Valimc.config(:world_path))
    state = %{dir: base && dir(base), dirty: MapSet.new(), timer: nil, writer: nil}

    # An owner that starts again writes what its predecessor published.
    case {ids(), state.dir} do
      {[_ | _] = ids, _} ->
        {:ok, schedule(%{state | dirty: MapSet.new(ids, &namespace/1)})}

      {[], nil} ->
        {:ok, state}

      {[], dir} ->
        case read_all(dir) do
          {:ok, rows} ->
            :ets.insert(__MODULE__, rows)
            {:ok, state}

          {:error, reason} ->
            {:stop, {:command_storage_unavailable, reason}}
        end
    end
  end

  @impl true
  def handle_call({:change, id, fun}, _from, state) do
    before = get(id)
    {reply, tag} = fun.(before)
    if tag == before, do: {:reply, {:ok, reply}, state}, else: put(id, tag, reply, state)
  catch
    kind, reason -> {:reply, {:failed, kind, reason, __STACKTRACE__}, state}
  end

  defp put(id, {:compound, fields} = tag, reply, state) do
    if fields == %{},
      do: :ets.delete(__MODULE__, id),
      else: :ets.insert(__MODULE__, {id, tag})

    state = %{state | dirty: MapSet.put(state.dirty, namespace(id))}
    {:reply, {:ok, reply}, schedule(state)}
  end

  @impl true
  def handle_info(:write, %{writer: nil} = state) do
    %{dir: dir, dirty: dirty} = state

    task =
      Task.Supervisor.async_nolink(Valimc.TransferWorkers, fn -> write_all(dir, dirty) end)

    {:noreply, %{state | timer: nil, dirty: MapSet.new(), writer: {task.ref, dirty}}}
  end

  def handle_info(:write, state), do: {:noreply, %{state | timer: nil}}

  def handle_info({ref, :ok}, %{writer: {ref, _}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, schedule(%{state | writer: nil})}
  end

  # A write that failed is tried again with the next.
  def handle_info({:DOWN, ref, :process, _, _}, %{writer: {ref, namespaces}} = state),
    do: {:noreply, schedule(%{state | writer: nil, dirty: MapSet.union(state.dirty, namespaces)})}

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{dir: dir} = state) do
    # The task's file must not replace the last one.
    unwritten =
      with {ref, namespaces} <- state.writer do
        receive do
          {^ref, :ok} -> MapSet.new()
          {:DOWN, ^ref, :process, _, _} -> namespaces
        after
          5_000 -> namespaces
        end
      else
        nil -> MapSet.new()
      end

    if dir, do: write_all(dir, MapSet.union(state.dirty, unwritten))
    :ok
  end

  defp schedule(%{dir: nil} = state), do: %{state | dirty: MapSet.new()}

  defp schedule(%{timer: nil, writer: nil} = state) do
    if MapSet.size(state.dirty) == 0,
      do: state,
      else: %{state | timer: Process.send_after(self(), :write, @write_after)}
  end

  defp schedule(state), do: state

  defp namespace(id), do: id |> String.split(":", parts: 2) |> hd()

  # ---- files ----

  @doc "The directory of the storages' files in the ValiMC world at `base`."
  def dir(base), do: Path.join(base, "command_storage")

  defp write_all(dir, namespaces) do
    for namespace <- namespaces do
      prefix = namespace <> ":"

      contents =
        for id <- ids(),
            String.starts_with?(id, prefix),
            tag = get(id),
            tag != {:compound, %{}},
            into: %{},
            do: {String.replace_prefix(id, prefix, ""), tag}

      :ok = DurableFile.write(Path.join(dir, namespace <> ".dat"), encode(contents))
    end

    :ok
  end

  defp encode(contents) do
    NBT.write_compressed(
      {:compound,
       %{
         "data" => {:compound, %{"contents" => {:compound, contents}}},
         "DataVersion" => {:int, Schema.data_version()}
       }},
      :gzip
    )
  end

  defp read_all(dir) do
    dir
    |> Path.join("*.dat")
    |> Path.wildcard()
    |> Enum.reduce_while({:ok, []}, fn path, {:ok, rows} ->
      case read(path) do
        {:ok, contents} ->
          namespace = Path.basename(path, ".dat")

          {:cont,
           {:ok, for({name, tag} <- contents, do: {namespace <> ":" <> name, tag}) ++ rows}}

        error ->
          {:halt, error}
      end
    end)
  end

  defp read(path) do
    with {:ok, bytes} <- File.read(path),
         {:ok, root} <- NBT.read_compressed(bytes, :gzip),
         {:ok, _} <- DataFix.readable(:data, root),
         {:compound, %{"data" => {:compound, %{"contents" => {:compound, contents}}}}} <- root do
      {:ok, for({name, {:compound, _} = tag} <- contents, do: {name, tag})}
    else
      {:error, reason} -> {:error, {path, reason}}
      _ -> {:error, {path, :invalid_command_storage}}
    end
  end

  @doc "Takes the storages of the vanilla world at `source` into the ValiMC world at `base`."
  def import_files(source, base) do
    files = Path.wildcard(Path.join(source, "data/*/command_storage.dat"))

    Enum.reduce_while(files, :ok, fn path, :ok ->
      namespace = path |> Path.dirname() |> Path.basename()

      with {:ok, contents} <- read(path),
           :ok <-
             DurableFile.write(
               Path.join(dir(base), namespace <> ".dat"),
               encode(Map.new(contents))
             ) do
        {:cont, :ok}
      else
        error -> {:halt, error}
      end
    end)
  end

  @doc "Writes the storages of the ValiMC world at `base` where vanilla keeps them in `destination`."
  def export_files(base, destination) do
    # `.` and `..` are namespaces vanilla allows but no directories of their own.
    for path <- Path.wildcard(Path.join(dir(base), "*.dat")),
        namespace = Path.basename(path, ".dat"),
        namespace not in [".", ".."] do
      target = Path.join([destination, "data", namespace, "command_storage.dat"])
      File.mkdir_p!(Path.dirname(target))
      File.cp!(path, target)
    end

    :ok
  end
end
