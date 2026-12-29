defmodule Valimc.Storage.DataPack do
  @moduledoc """
  The data packs in `WORLD/datapacks` (`FolderRepositorySource`, `Pack`,
  VMC-053r1): finds them, reads their `pack.mcmeta` and gives the files of a
  list of packs as vanilla's resource manager stacks them.

  A pack is a folder or a zip with a `pack.mcmeta`. A later pack goes over an
  earlier one, within a pack an overlay for this version goes over the pack's
  own files, and a pack's filter hides files of the packs below it.
  """
  require Logger
  alias Valimc.Data.NBT
  alias Valimc.Storage.DurableFile
  alias Valimc.Text.{Codec, Identifier}

  # `DATA_PACK_FORMAT_MAJOR` and `_MINOR` of the pinned version.
  @format Valimc.Data.Version.data_pack()
  @last_minor 2_147_483_647

  defstruct [:id, :name, :path, :description, features: [], overlays: [], filter: []]

  @doc "The folder of the packs in the world at `base`."
  def dir(base), do: Path.join(base, "datapacks")

  @doc "The packs in the world at `base`, by ID; nil has none."
  def discover(nil), do: []

  def discover(base) do
    dir = dir(base)

    case File.ls(dir) do
      {:ok, names} -> names |> Enum.sort() |> Enum.flat_map(&pack(Path.join(dir, &1), &1))
      {:error, _} -> []
    end
  end

  defp pack(path, name) do
    with {:ok, bytes} <- metadata(path),
         {:ok, %{"pack" => %{"description" => description}} = meta} <- JSON.decode(bytes),
         {:ok, description} <- Codec.decode(Valimc.Text.from_json(description)) do
      [
        %__MODULE__{
          id: "file/" <> name,
          name: name,
          path: path,
          description: description,
          features: features(meta),
          overlays: overlays(meta),
          filter: filter(meta)
        }
      ]
    else
      :no_pack ->
        []

      reason ->
        Logger.warning("Ignoring the data pack #{name}: #{inspect(reason)}")
        []
    end
  catch
    {:invalid, reason} ->
      Logger.warning("Ignoring the data pack #{name}: #{reason}")
      []
  end

  # A link could lead anywhere, so a pack with one is left out.
  defp metadata(path) do
    case File.lstat(path) do
      {:ok, %{type: :directory}} ->
        with {:ok, bytes} <- File.read(Path.join(path, "pack.mcmeta")) do
          if link?(path), do: {:error, :symbolic_link}, else: {:ok, bytes}
        else
          _ -> :no_pack
        end

      {:ok, %{type: :regular}} ->
        if String.ends_with?(path, ".zip"), do: zip_metadata(path), else: :no_pack

      {:ok, %{type: :symlink}} ->
        {:error, :symbolic_link}

      _ ->
        :no_pack
    end
  end

  defp zip_metadata(path) do
    case unzip(path, &(&1 == "pack.mcmeta")) do
      {:ok, [{_, bytes}]} -> {:ok, bytes}
      {:ok, []} -> {:error, :no_metadata}
      error -> error
    end
  end

  defp link?(dir) do
    dir
    |> File.ls!()
    |> Enum.any?(fn name ->
      path = Path.join(dir, name)

      case File.lstat(path) do
        {:ok, %{type: :symlink}} -> true
        {:ok, %{type: :directory}} -> link?(path)
        _ -> false
      end
    end)
  end

  defp features(%{"features" => %{"enabled" => names}}) when is_list(names) do
    for name <- names, name = identifier(name), name != "minecraft:vanilla", do: name
  end

  defp features(_meta), do: []

  defp identifier(name) do
    with true <- is_binary(name), {:ok, id} <- Identifier.parse(name) do
      id
    else
      _ -> throw({:invalid, "bad identifier #{inspect(name)}"})
    end
  end

  # The directories of the overlays made for this version, the lowest first.
  defp overlays(%{"overlays" => %{"entries" => entries}}) when is_list(entries) do
    # A pack with a bad name is refused, even if no overlay of that name counts here.
    for %{"directory" => directory} <- entries,
        not is_binary(directory) or directory in [".", ".."] or
          not (directory =~ ~r/\A[-_a-zA-Z0-9.]+\z/),
        do: throw({:invalid, "bad overlay #{inspect(directory)}"})

    for %{"directory" => directory} = entry <- entries, applies?(entry), do: directory
  end

  defp overlays(_meta), do: []

  defp applies?(%{"min_format" => from, "max_format" => to}),
    do: @format >= format(from, 0) and @format <= format(to, @last_minor)

  defp applies?(%{"formats" => [from, to]}),
    do: applies?(%{"min_format" => from, "max_format" => [to, 0]})

  defp applies?(%{"formats" => %{"min_inclusive" => from, "max_inclusive" => to}}),
    do: applies?(%{"formats" => [from, to]})

  defp applies?(%{"formats" => format}) when is_integer(format),
    do: applies?(%{"formats" => [format, format]})

  defp applies?(_entry), do: false

  defp format([major], minor), do: format(major, minor)

  defp format([major, minor | _], _) when is_integer(major) and is_integer(minor),
    do: {major, minor}

  defp format(major, minor) when is_integer(major), do: {major, minor}
  defp format(other, _minor), do: throw({:invalid, "bad format #{inspect(other)}"})

  defp filter(%{"filter" => %{"block" => patterns}}) when is_list(patterns) do
    for %{} = pattern <- patterns, do: {regex(pattern["namespace"]), regex(pattern["path"])}
  end

  defp filter(_meta), do: []

  defp regex(nil), do: ~r//

  defp regex(source) do
    with true <- is_binary(source), {:ok, regex} <- Regex.compile(source) do
      regex
    else
      _ -> throw({:invalid, "bad pattern #{inspect(source)}"})
    end
  end

  # ## The choice

  @doc """
  The packs chosen for the world at `base`, the lowest first, and those
  that are not: `{enabled, disabled}`, IDs; empty for a world that never chose.
  """
  def choice!(nil), do: {[], []}

  def choice!(base) do
    with {:ok, text} <- File.read(choice_path(base)),
         {:ok, %{"enabled" => enabled, "disabled" => disabled}} <- JSON.decode(text) do
      {enabled, disabled}
    else
      {:error, :enoent} -> {[], []}
      reason -> raise "Cannot read #{choice_path(base)}: #{inspect(reason)}"
    end
  end

  @doc """
  The packs the world at `base` starts with, the lowest first and vanilla's own among
  them: those chosen, then those that are new.
  """
  def at_start(base) do
    {enabled, disabled} = first_choice(base)
    enabled = if "vanilla" in enabled, do: enabled, else: ["vanilla" | enabled]
    available = Map.new(built_in() ++ discover(base), &{&1.id, &1})

    new =
      for {id, %{features: []}} <- Enum.sort(available),
          id not in enabled and id not in disabled,
          do: id

    for id <- enabled ++ new, pack = available[id], do: pack
  end

  @doc """
  The choice of `choice!/1`; a world that never chose starts with
  `initial-enabled-packs` and without `initial-disabled-packs`.
  """
  def first_choice(base) do
    with {[], []} <- choice!(base),
         do: {Valimc.config(:initial_enabled_packs), Valimc.config(:initial_disabled_packs)}
  end

  @features ~w(minecart_improvements redstone_experiments trade_rebalance)

  @doc "Vanilla's own packs: `vanilla`, and those that need a world made for them."
  def built_in do
    for name <- ["vanilla" | @features] do
      features = if name in @features, do: ["minecraft:" <> name], else: []
      %__MODULE__{id: name, name: name, features: features}
    end
  end

  def choose(base, {enabled, disabled}),
    do:
      DurableFile.write(
        choice_path(base),
        JSON.encode!(%{"enabled" => enabled, "disabled" => disabled}) <> "\n"
      )

  defp choice_path(base), do: Path.join(base, "datapacks.json")

  @doc "Takes the packs and the choice (`DataPacks` of `level.dat`) of the vanilla world at `source`."
  def import(source, base, level) do
    copy(source, base)

    with {:compound, %{"Enabled" => enabled, "Disabled" => disabled}} <- level["DataPacks"],
         enabled = ids(enabled),
         true <- enabled != ["vanilla"] do
      choose(base, {enabled, ids(disabled)})
    else
      _ -> :ok
    end
  end

  @doc "Puts the packs into the vanilla world at `destination` and gives its `DataPacks`."
  def export(base, destination) do
    copy(base, destination)
    {enabled, disabled} = choice!(base)
    enabled = if enabled == [], do: ["vanilla"], else: enabled
    list = fn ids -> NBT.list(Enum.map(ids, &{:string, &1})) end
    {:compound, %{"Enabled" => list.(enabled), "Disabled" => list.(disabled)}}
  end

  defp ids(list), do: for({:string, id} <- NBT.items(list), do: id)

  defp copy(from, to) do
    if File.dir?(dir(from)) do
      File.mkdir_p!(to)
      File.cp_r!(dir(from), dir(to))
    end

    :ok
  end

  # ## Files

  @doc """
  The files of `packs` (the lowest first) in `data/NAMESPACE/DIRECTORY/`
  that end in `extension`: `%{id => [bytes]}`, each pack's that has one, the
  lowest first. `vanilla` are the files of vanilla's own pack, `%{id => file}`.
  """
  def stacks(packs, directory, extension, vanilla \\ %{}) do
    for {id, stack} <- sourced(packs, directory, extension, vanilla),
        into: %{},
        do: {id, Enum.map(stack, &elem(&1, 1))}
  end

  @doc "`stacks/4` with the pack each file is from: `%{id => [{pack, file}]}`."
  def sourced(packs, directory, extension, vanilla \\ %{}) do
    Enum.reduce(packs, %{}, fn pack, stacks ->
      stacks =
        if pack.filter == [],
          do: stacks,
          else:
            Map.reject(stacks, fn {id, _} -> hidden?(pack.filter, id, directory, extension) end)

      pack
      |> files(directory, extension, vanilla)
      |> Enum.reduce(stacks, fn {id, bytes}, stacks ->
        Map.update(stacks, id, [{pack.id, bytes}], &(&1 ++ [{pack.id, bytes}]))
      end)
    end)
  end

  @doc "The file of the highest pack that has it, for each ID (`stacks/4`)."
  def highest(packs, directory, extension, vanilla \\ %{}) do
    for {id, stack} <- stacks(packs, directory, extension, vanilla),
        into: %{},
        do: {id, List.last(stack)}
  end

  defp hidden?(patterns, id, directory, extension) do
    [namespace, path] = String.split(id, ":", parts: 2)
    file = "#{directory}/#{path}#{extension}"

    Enum.any?(patterns, fn {match, _} -> namespace =~ match end) and
      Enum.any?(patterns, fn {_, match} -> file =~ match end)
  end

  defp files(%{path: nil, id: "vanilla"}, _directory, _extension, vanilla), do: vanilla
  # A feature pack of vanilla's, which no world here has.
  defp files(%{path: nil}, _directory, _extension, _vanilla), do: %{}

  defp files(pack, directory, extension, _vanilla) do
    roots = Enum.map(["" | Enum.map(pack.overlays, &(&1 <> "/"))], &(&1 <> "data/"))

    found =
      if String.ends_with?(pack.path, ".zip") and File.regular?(pack.path),
        do: zipped(pack.path, roots, directory, extension),
        else: in_folder(pack.path, roots, directory, extension)

    # A later root is an overlay over the ones before it.
    for root <- roots, {^root, id, bytes} <- found, into: %{}, do: {id, bytes}
  end

  defp zipped(path, roots, directory, extension) do
    located = &located(&1, roots, directory, extension)

    case unzip(path, &(located.(&1) != nil)) do
      {:ok, entries} ->
        for {name, bytes} <- entries, {root, id} = located.(name), do: {root, id, bytes}

      {:error, reason} ->
        Logger.warning("Cannot read the data pack #{path}: #{inspect(reason)}")
        []
    end
  end

  # Mojang's IDs only: a file of another name is not found.
  defp located(name, roots, directory, extension) do
    Enum.find_value(roots, fn root ->
      with true <- String.starts_with?(name, root) and String.ends_with?(name, extension),
           [namespace, path] <-
             name |> String.replace_prefix(root, "") |> String.split("/", parts: 2),
           true <- String.starts_with?(path, directory <> "/"),
           path =
             path
             |> String.replace_prefix(directory <> "/", "")
             |> String.replace_suffix(extension, ""),
           {:ok, id} <- Identifier.parse(namespace <> ":" <> path) do
        {root, id}
      else
        _ -> nil
      end
    end)
  end

  defp in_folder(pack, roots, directory, extension) do
    for root <- roots,
        namespace <- names(Path.join(pack, root)),
        base = Path.join([pack, root, namespace, directory]),
        path <- walk(base, ""),
        {^root, id} <- [
          located("#{root}#{namespace}/#{directory}/#{path}", roots, directory, extension)
        ],
        {:ok, bytes} <- [File.read(Path.join(base, path))],
        do: {root, id, bytes}
  end

  defp names(dir) do
    case File.ls(dir) do
      {:ok, names} -> names
      {:error, _} -> []
    end
  end

  defp walk(base, below) do
    for name <- names(Path.join(base, below)),
        path = Path.join(below, name),
        found <-
          (case File.lstat(Path.join(base, path)) do
             {:ok, %{type: :directory}} -> walk(base, path)
             {:ok, %{type: :regular}} -> [path]
             _ -> []
           end),
        do: found
  end

  # The entries of a zip whose name `keep` takes, in memory.
  defp unzip(path, keep) do
    keep = fn {:zip_file, name, _info, _comment, _offset, _size} -> keep.(to_string(name)) end

    with {:ok, entries} <-
           :zip.unzip(String.to_charlist(path), [:memory, file_filter: keep]),
         do: {:ok, for({name, bytes} <- entries, do: {to_string(name), bytes})}
  end

  # ## Creating one

  @doc "Whether vanilla lets a pack be created with this name."
  def valid_name?(name), do: name not in [".", ".."] and name =~ ~r/\A[-._a-z0-9]+\z/

  @doc "Whether every system can hold a folder of this name (`FileUtil.isPathPartPortable`)."
  def portable_name?(name),
    do:
      not (name =~
             ~r/\A(?:.*\.|(?:COM|CLOCK\$|CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\..*)?)\z/i)

  @doc "Makes an empty pack in the world at `base`: `:ok`, `:exists` or `{:error, reason}`."
  def create(nil, _name, _description), do: {:error, :no_world}

  def create(base, name, description) do
    path = Path.join(dir(base), name)
    {major, _} = @format
    description = JSON.encode!(Valimc.Text.to_json(description))

    meta = """
    {
      "pack": {
        "description": #{description},
        "max_format": #{major},
        "min_format": #{major}
      }
    }
    """

    if match?({:ok, _}, File.lstat(path)) do
      :exists
    else
      with :ok <- File.mkdir_p(Path.join(path, "data")),
           do: File.write(Path.join(path, "pack.mcmeta"), meta)
    end
  end
end
