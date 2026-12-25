defmodule Valimc.Storage.PackRegistries do
  @moduledoc """
  The registries a client is told of out of a world's data packs
  (`RegistryDataLoader`, VMC-008c1), read once, when the world starts.

  Of the files `data/NAMESPACE/REGISTRY/` the highest pack's counts; the elements get
  their ids in the order of their files' names, vanilla's among them. A file that is no
  such element, or a registry that may not be empty and is, or a tag of one that names what
  is not there, stops the start with vanilla's outline of all of them.
  """
  alias Valimc.Data.{Registries, Tags}
  alias Valimc.Protocol.RegistryFormats
  alias Valimc.Protocol.RegistryFormats.Reader
  alias Valimc.Storage.{DataPack, PackTags, SavedBiomes}

  @doc """
  The tags of a world that starts with `packs` (the lowest first, vanilla's among
  them), with what the packs make of the registries. `requirement` reads the loot
  conditions in them (`RegistryFormats.read/3`).
  """
  def load!(packs, requirement) do
    if Enum.any?(packs, &(&1.path != nil)),
      do: read!(packs, requirement),
      else: Tags.vanilla()
  end

  @doc """
  Puts the registries and tags of the world at `base` in force for an import or export,
  which runs without the server. A world without packs has vanilla's, which are there.
  """
  def open!(base) do
    in_force!(base)
    SavedBiomes.open!(base)
  end

  @doc "As `open!/1`, for what reads no saved chunk."
  def in_force!(base) do
    packs = DataPack.at_start(base)

    if Enum.any?(packs, &(&1.path != nil)) do
      packs |> load!(fn _asked, _json -> :ok end) |> Tags.prepare() |> Tags.publish()
      Valimc.Protocol.Data.load!()
      Valimc.World.Dimension.load!()
      Valimc.Data.BlockFacts.install!()
    end

    :ok
  end

  defp read!(packs, requirement) do
    files =
      for registry <- RegistryFormats.registries(),
          files = files(packs, registry),
          changed?(files, registry),
          into: %{},
          do: {registry, files}

    names = Map.new(files, fn {registry, files} -> {registry, order(registry, files)} end)

    registries =
      Map.new(names, fn {registry, names} -> {registry, Registries.registry(names)} end)

    {tags, unbound} = PackTags.load_first(packs, registries)

    # Elements also name what stays the server's own.
    unsent =
      Map.new(Registries.unsent(), &{&1, Registries.registry(Map.keys(files(packs, &1)))})

    known = Map.put(tags, :registries, Map.merge(registries, unsent))

    read =
      Tags.reading(known, fn ->
        for {registry, files} <- files, {name, {pack, bytes}} when bytes != nil <- files do
          {registry, name, element(registry, name, pack, bytes, requirement)}
        end
      end)

    failed = for {registry, name, {:error, reason}} <- read, do: {registry, name, reason}
    failed = if failed == [], do: together(read, names), else: failed
    empty = for {registry, []} <- names, RegistryFormats.filled?(registry), do: registry

    if failed != [] or empty != [] or unbound != [],
      do: raise(outline(failed, empty, unbound))

    elements =
      Enum.group_by(read, &elem(&1, 0), fn {_, name, {:ok, element}} -> {name, element} end)

    if registries == %{},
      do: tags,
      else:
        Map.put(
          tags,
          :registries,
          Map.new(names, fn {registry, names} ->
            {registry, Registries.registry(names, Map.new(elements[registry] || []))}
          end)
        )
  end

  # The highest file of each element: `{pack, bytes}`, without bytes for vanilla's own.
  defp files(packs, "minecraft:" <> directory = registry) do
    vanilla = Map.new(Registries.vanilla(registry), &{&1, nil})

    for {name, stack} <- DataPack.sourced(packs, directory, ".json", vanilla),
        into: %{},
        do: {name, List.last(stack)}
  end

  defp changed?(files, registry) do
    Enum.any?(files, fn {_, {_, bytes}} -> bytes != nil end) or
      map_size(files) != length(Registries.vanilla(registry))
  end

  # Identifiers go by their path first, which here is the file's.
  defp order("minecraft:" <> directory, files) do
    files
    |> Map.keys()
    |> Enum.sort_by(fn name ->
      [namespace, path] = String.split(name, ":", parts: 2)
      {directory <> "/" <> path <> ".json", namespace}
    end)
  end

  defp element(registry, name, pack, bytes, requirement) do
    with {:ok, json} <- JSON.decode(bytes),
         {:ok, tag} <- RegistryFormats.read(registry, json, requirement) do
      {:ok, %{tag: tag, facts: Reader.plain(tag)}}
    else
      {:error, reason} when is_binary(reason) ->
        {:error, "Failed to parse #{name} from pack #{pack}: #{reason}"}

      {:error, reason} ->
        {:error, "Failed to parse #{name} from pack #{pack}: Not JSON: #{inspect(reason)}"}
    end
  end

  # `RegistryValidator`: what elements that each load are refused for together.
  defp together(read, names) do
    own = Enum.group_by(read, &elem(&1, 0), fn {_, name, {:ok, e}} -> {name, e.facts} end)

    for {registry, names} <- names,
        facts =
          registry
          |> RegistryFormats.vanilla()
          |> Map.take(names)
          |> Map.merge(Map.new(own[registry] || [])),
        {name, reason} <- RegistryFormats.together(registry, facts),
        do: {registry, name, reason}
  end

  # `RegistryDataLoader.logErrors`.
  defp outline(failed, empty, unbound) do
    registries =
      Enum.map(failed ++ unbound, &elem(&1, 0))
      |> Enum.concat(empty)
      |> Enum.uniq()
      |> Enum.sort()

    lines =
      for registry <- registries do
        [
          "\n> Errors in registry #{registry}:",
          if(registry in empty, do: "\n>> Registry must be non-empty: #{registry}", else: []),
          for(
            {^registry, names} <- unbound,
            do: ["\n>> Tags name what is not there: ", named(names)]
          ),
          for({^registry, name, reason} <- Enum.sort(failed), do: "\n>> #{name}: #{reason}")
        ]
      end

    IO.iodata_to_binary(["Failed to load registries due to errors", lines])
  end

  defp named(names), do: names |> Enum.uniq() |> Enum.sort() |> Enum.join(", ")
end
