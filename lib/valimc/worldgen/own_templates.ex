defmodule Valimc.Worldgen.OwnTemplates do
  @moduledoc """
  The structures a world saved itself (`StructureTemplateManager`, VMC-054c), in
  `WORLD/generated/NAMESPACE/structure/PATH.nbt` as vanilla keeps them, and behind
  them those of its data packs (VMC-053r7), `data/NAMESPACE/structure/PATH.nbt`. Both
  go ahead of vanilla's wherever a structure is placed by hand.

  A structure is read from its file when it is first asked for and kept until it
  is let go (`forget/1`) or the packs are loaded again (`packs/1`). One that
  redstone saved is only in memory, as in vanilla. At most #{1024} are kept: one
  that came from a file makes room, one that is only in memory does not.
  """
  use GenServer
  require Logger
  alias Valimc.Data.NBT
  alias Valimc.Storage.DurableFile
  alias Valimc.Text.Identifier
  alias Valimc.Worldgen.StructureFile

  @most 1024
  # The most a file may hold, packed and unpacked.
  @packed 16 * 1024 * 1024
  @limits %{NBT.disk_limits() | bytes: 128 * 1024 * 1024}
  @timeout 60_000
  # What Windows cannot name a file (`FileUtil.isPathPartPortable`).
  @reserved ~r/\A(?:.*\.|(?:COM|CLOCK\$|CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\..*)?)\z/i

  @typedoc "Its size, who saved it (`?` when it was read from a file) and what the generator places."
  @type kept :: %{size: tuple(), author: String.t(), handle: reference()}

  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "The world's own structure `id`, or nil."
  @spec get(String.t()) :: kept() | nil
  def get(server \\ __MODULE__, id), do: GenServer.call(server, {:get, id}, @timeout)

  @doc """
  Keeps `template` as `id`, saved by `author`, and writes its file unless `file`
  is false: whether that went well.
  """
  def put(server \\ __MODULE__, id, template, author, file),
    do: GenServer.call(server, {:put, id, template, author, file}, @timeout)

  @doc "Lets go of `id` (`remove`): the next to ask for it reads its file again."
  def forget(server \\ __MODULE__, id), do: GenServer.call(server, {:forget, id}, @timeout)

  @doc "The packs were loaded again, with the structures `files` (`%{id => bytes}`): lets go of all."
  def packs(server \\ __MODULE__, files), do: GenServer.call(server, {:packs, files}, @timeout)

  @doc "`{id, handle}` of every one there is, which a jigsaw may draw from."
  def all(server \\ __MODULE__), do: GenServer.call(server, :all, @timeout)

  @doc "The identifiers that have a file, the world's or a pack's (`listTemplates`)."
  def list(server \\ __MODULE__), do: GenServer.call(server, :list, @timeout)

  @doc "The path of `id` below `generated`, or nil where no file may be (`TemplatePathFactory`)."
  def path(id) do
    with {:ok, id} <- Identifier.parse(id),
         [namespace, path] = String.split(id, ":", parts: 2),
         parts = String.split(path, "/"),
         true <- namespace not in [".", ".."],
         true <- Enum.all?(parts, &(&1 not in ["", ".", ".."] and not (&1 =~ @reserved))) do
      Path.join([namespace, "structure" | parts]) <> ".nbt"
    else
      _ -> nil
    end
  end

  @impl true
  def init(opts) do
    base = Keyword.get(opts, :dir, Valimc.config(:world_path))
    {:ok, %{dir: base && Path.join(base, "generated"), kept: %{}, packs: %{}}}
  end

  @impl true
  def handle_call({:get, id}, _from, state) do
    {kept, state} = load(state, id)
    {:reply, kept && Map.delete(kept, :file), state}
  end

  def handle_call({:put, id, template, author, file}, _from, state) do
    path = path(id)

    with true <- path != nil or not file,
         {:ok, kept} <- compiled(template, author, file),
         {:ok, state} <- keep(state, id, kept),
         :ok <- if(file, do: write(state, path, template), else: :ok) do
      {:reply, true, state}
    else
      false ->
        {:reply, false, state}

      {:error, reason} ->
        Logger.warning("Structure #{id} not saved: #{inspect(reason)}")
        {:reply, false, state}
    end
  end

  def handle_call({:forget, id}, _from, state),
    do: {:reply, :ok, %{state | kept: Map.delete(state.kept, id)}}

  def handle_call({:packs, files}, _from, state),
    do: {:reply, :ok, %{state | kept: %{}, packs: files}}

  def handle_call(:list, _from, state), do: {:reply, ids(state), state}

  def handle_call(:all, _from, state) do
    state = Enum.reduce(ids(state), state, fn id, state -> state |> load(id) |> elem(1) end)
    {:reply, for({id, kept} <- state.kept, do: {id, kept.handle}), state}
  end

  defp load(state, id) do
    with nil <- state.kept[id],
         {:ok, template} <- read(state, id),
         {:ok, kept} <- compiled(template, "?", true),
         {:ok, state} <- keep(state, id, kept) do
      {kept, state}
    else
      %{} = kept ->
        {kept, state}

      {:error, reason} ->
        Logger.error("Couldn't load structure #{id}: #{inspect(reason)}")
        {nil, state}

      _ ->
        {nil, state}
    end
  end

  defp own_path(%{dir: nil}, _id), do: nil

  defp own_path(%{dir: dir}, id),
    do: with(path when path != nil <- path(id), do: Path.join(dir, path))

  # The bytes of the world's own file, or nil.
  defp saved(nil), do: nil

  defp saved(path) do
    case File.stat(path) do
      {:ok, %{type: :regular, size: size}} when size > @packed ->
        {:error, :too_large}

      {:ok, %{type: :regular}} ->
        with {:ok, bytes} <- File.read(path), do: bytes

      {:error, reason} when reason not in [:enoent, :enotdir] ->
        {:error, reason}

      _ ->
        nil
    end
  end

  defp read(state, id) do
    case saved(own_path(state, id)) || state.packs[id] do
      nil ->
        nil

      {:error, _} = error ->
        error

      bytes when byte_size(bytes) > @packed ->
        {:error, :too_large}

      bytes ->
        with {:ok, root} <- NBT.read_compressed(bytes, :gzip, @limits),
             do: StructureFile.read(root)
    end
  rescue
    # A file anyone may have put there says anything.
    error -> {:error, error}
  end

  # `file`: whether its file holds the same, so that it can be let go of.
  defp compiled(template, author, file) do
    with {:ok, handle} <- Valimc.Native.worldgen_own_template(StructureFile.entry(template)),
         do: {:ok, %{size: template.size, author: author, handle: handle, file: file}}
  end

  defp keep(%{kept: kept} = state, id, entry) do
    cond do
      is_map_key(kept, id) or map_size(kept) < @most ->
        {:ok, %{state | kept: Map.put(kept, id, entry)}}

      from_file = Enum.find_value(kept, fn {id, kept} -> if kept.file, do: id end) ->
        {:ok, %{state | kept: kept |> Map.delete(from_file) |> Map.put(id, entry)}}

      true ->
        {:error, :too_many_structures}
    end
  end

  # A world in memory has no files to write.
  defp write(%{dir: nil}, _path, _template), do: :ok

  defp write(state, path, template) do
    file = template |> StructureFile.write() |> NBT.write_compressed(:gzip, @limits)
    DurableFile.write(Path.join(state.dir, path), file)
  end

  defp ids(%{packs: packs} = state),
    do: (saved_ids(state) ++ Map.keys(packs)) |> Enum.uniq() |> Enum.sort()

  defp saved_ids(%{dir: nil}), do: []

  defp saved_ids(%{dir: dir}) do
    files =
      for namespace <- names(dir),
          root = Path.join([dir, namespace, "structure"]),
          path <- below(root, "", 0),
          {:ok, id} <- [Identifier.parse(namespace <> ":" <> path)],
          do: id

    Enum.take(files, @most)
  end

  defp below(_root, _path, depth) when depth > 16, do: []

  defp below(root, path, depth) do
    Enum.flat_map(names(Path.join(root, path)), fn name ->
      if String.ends_with?(name, ".nbt"),
        do: [Path.join(path, String.replace_suffix(name, ".nbt", ""))],
        else: below(root, Path.join(path, name), depth + 1)
    end)
  end

  defp names(dir) do
    case File.ls(dir) do
      {:ok, names} -> Enum.sort(names)
      _ -> []
    end
  end
end
