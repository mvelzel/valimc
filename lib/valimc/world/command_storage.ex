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
  copy it; the changed ones are written soon after (`DelayedWrite`).
  """
  use GenServer
  alias Valimc.Data.NBT
  alias Valimc.Storage.{DataFix, DurableFile, Schema}
  alias Valimc.World.DelayedWrite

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
    dir = base && dir(base)
    state = %{writes: DelayedWrite.new(dir && (&write_all(dir, &1)))}

    # An owner that starts again writes what its predecessor published.
    case {ids(), dir} do
      {[_ | _] = ids, _} ->
        {:ok, changed(state, Enum.map(ids, &namespace/1))}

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

    {:reply, {:ok, reply}, changed(state, [namespace(id)])}
  end

  @impl true
  def handle_info(message, state),
    do: {:noreply, %{state | writes: DelayedWrite.handle(state.writes, message)}}

  @impl true
  def terminate(_reason, state), do: DelayedWrite.flush(state.writes)

  defp changed(state, namespaces),
    do: %{state | writes: DelayedWrite.changed(state.writes, namespaces)}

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

    # Each on its own: one that does not read stops no other.
    results =
      for path <- files, namespace = path |> Path.dirname() |> Path.basename() do
        with {:ok, contents} <- read(path),
             do:
               DurableFile.write(
                 Path.join(dir(base), namespace <> ".dat"),
                 encode(Map.new(contents))
               )
      end

    Enum.find(results, :ok, &(&1 != :ok))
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
