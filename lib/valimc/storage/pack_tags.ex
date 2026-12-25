defmodule Valimc.Storage.PackTags do
  @moduledoc """
  Tags out of data packs (`TagLoader`): the entries of all packs together, from
  the last that replaces. A tag that names something missing which it does not
  call optional, or that holds itself, is left out, and a file that cannot be read
  is passed over; the log says so in vanilla's words.

  `load/2` gives every registry's tags with vanilla's among them, in the form of
  `Valimc.Data.Tags`; the files of vanilla's come from `priv/registry/tag_files.json`,
  so that what a pack puts in a tag reaches the tags that hold it.
  """
  require Logger
  alias Valimc.Data.{Facts, Tags}
  alias Valimc.Protocol.Data
  alias Valimc.Storage.DataPack
  alias Valimc.Text.Identifier

  # Registries no client is told of, whose entries have names here, no ids: where
  # vanilla's are. A pack's own are those it has a file of.
  @named %{
    "villager_trade" => {"loot/trades.json", ["trades"]},
    "worldgen/feature" => {"worldgen/features.json", []},
    "worldgen/structure" => {"worldgen/structures.json", []}
  }

  @doc """
  The tags of every registry with `packs`, the lowest first and vanilla's among
  them. A registry left without any keeps those of `before`, as vanilla's reload does.
  """
  def load(packs, before \\ %{}) do
    if Enum.any?(packs, &(&1.path != nil)), do: loaded(packs, before), else: Tags.vanilla()
  end

  defp loaded(packs, before) do
    %{"tags" => tags, "entries" => entries} = Facts.read!("registry/tag_files.json")

    vanilla =
      for {"minecraft:" <> name = registry, files} <- tags,
          is_map_key(Tags.vanilla(), registry),
          {tag, values} <- files,
          into: %{},
          do: {String.replace(tag, ":", ":" <> name <> "/"), %{"values" => values}}

    registries =
      for registry <-
            Enum.concat([
              Map.keys(Tags.vanilla()),
              Map.keys(entries),
              Map.keys(Data.registries())
            ]),
          "minecraft:" <> name = registry,
          uniq: true,
          do: name

    stacks =
      packs
      |> DataPack.sourced("tags", ".json", vanilla)
      |> Enum.reduce(%{}, fn {file, stack}, stacks ->
        case named(file, registries) do
          {name, tag} -> put_in(stacks, [Access.key(name, %{}), tag], stack)
          nil -> stacks
        end
      end)

    for name <- registries,
        registry = "minecraft:" <> name,
        built = registry(registry, name, stacks[name] || %{}, tags[registry], entries, packs),
        built = if(built == %{}, do: Map.get(before, registry, %{}), else: built),
        built != %{},
        into: %{},
        do: {registry, built}
  end

  # The registry a file under `tags/` is for and the tag it is of: `t:worldgen/biome/x`.
  defp named(file, registries) do
    [namespace, path] = String.split(file, ":", parts: 2)
    parts = String.split(path, "/")

    Enum.find_value([1, 2], fn depth ->
      {name, tag} = Enum.split(parts, depth)
      name = Enum.join(name, "/")

      if tag != [] and name in registries,
        do: {name, namespace <> ":" <> Enum.join(tag, "/")}
    end)
  end

  defp registry(registry, name, stacks, vanilla, entries, packs) do
    plain? =
      vanilla != nil and map_size(stacks) == map_size(vanilla) and
        Enum.all?(stacks, &match?({_, [{"vanilla", _}]}, &1))

    if plain?,
      do: Tags.vanilla()[registry],
      else: build(stacks, "tags/" <> name, finder(registry, name, entries[registry], packs))
  end

  defp finder(registry, name, entries, packs) do
    case @named do
      %{^name => {file, path}} ->
        there = Enum.reduce(path, Facts.read!(file), &Map.fetch!(&2, &1))
        ours = DataPack.highest(packs, name, ".json")
        &if is_map_key(there, &1) or is_map_key(ours, &1), do: &1

      _ when entries != nil ->
        ids = entries |> Enum.with_index() |> Map.new()
        &ids[&1]

      _ ->
        &Data.find_registry_id(registry, &1)
    end
  end

  @doc """
  The tags of `stacks` (`%{tag => [{pack, file}]}`, `DataPack.sourced/4`) out of
  `directory`, a file being its JSON or that JSON decoded. `find` gives what an
  element's name stands for, or nil for one that is not there.
  """
  def build(stacks, directory, find) do
    entries =
      for {id, stack} <- stacks,
          entries = entries(id, stack, directory),
          into: %{},
          do: {id, entries}

    entries
    |> in_order()
    |> Enum.reduce(%{}, fn id, built ->
      case members(entries[id], built, find) do
        {:ok, members} ->
          Map.put(built, id, members)

        {:missing, missing} ->
          Logger.error(
            "Couldn't load tag #{id} as it is missing following references: " <>
              Enum.map_join(missing, ", ", &told/1)
          )

          built
      end
    end)
  end

  # Nil where none of the files is JSON; one that is, but no tag file, makes an empty tag.
  defp entries(id, stack, directory) do
    entries =
      Enum.reduce(stack, nil, fn {pack, file}, entries ->
        with {:ok, form} <- decode(file),
             entries = entries || [],
             {_, {:ok, replace, more}} <- {entries, read(form)} do
          more = for {entry, required} <- more, do: {entry, required, pack}
          if replace, do: [more], else: [more | entries]
        else
          error ->
            [namespace, path] = String.split(id, ":", parts: 2)
            file = "#{namespace}:#{directory}/#{path}.json"
            Logger.error("Couldn't read tag list #{id} from #{file} in data pack #{pack}")
            if error == :error, do: entries, else: elem(error, 0)
        end
      end)

    entries && entries |> Enum.reverse() |> Enum.concat()
  end

  # `TagLoader.EntryWithSource`.
  defp told({{kind, id}, required, pack}),
    do: "#{if kind == :tag, do: "#"}#{id}#{if not required, do: "?"} (from #{pack})"

  defp decode(form) when is_map(form), do: {:ok, form}

  defp decode(bytes) do
    with {:error, _} <- JSON.decode(bytes), do: :error
  end

  defp read(%{"values" => values} = file) when is_list(values) do
    with replace when is_boolean(replace) <- Map.get(file, "replace", false),
         entries = Enum.map(values, &entry/1),
         false <- :error in entries do
      {:ok, replace, entries}
    else
      _ -> :error
    end
  end

  defp read(_form), do: :error

  defp entry(%{"id" => name} = entry) when is_binary(name) do
    with required when is_boolean(required) <- Map.get(entry, "required", true),
         {named, _} <- entry(name) do
      {named, required}
    else
      _ -> :error
    end
  end

  defp entry("#" <> name), do: entry(:tag, name)
  defp entry(name) when is_binary(name), do: entry(:element, name)
  defp entry(_other), do: :error

  defp entry(kind, name) do
    case Identifier.parse(name) do
      {:ok, id} -> {{kind, id}, true}
      :error -> :error
    end
  end

  defp members(entries, built, find) do
    {members, missing} =
      Enum.reduce(entries, {[], []}, fn {{kind, held}, required, _} = entry, {members, missing} ->
        found =
          case kind do
            :element -> with element when element != nil <- find.(held), do: [element]
            :tag -> built[held]
          end

        cond do
          found != nil -> {[found | members], missing}
          required -> {members, [entry | missing]}
          true -> {members, missing}
        end
      end)

    if missing == [],
      do: {:ok, members |> Enum.reverse() |> Enum.concat() |> Enum.uniq()},
      else: {:missing, Enum.reverse(missing)}
  end

  # `DependencySorter`: each tag after those it holds. Of a circle the reference
  # that closes it does not count, those that are not optional coming first.
  defp in_order(entries) do
    ids = Enum.sort(Map.keys(entries))

    holds =
      for wanted <- [true, false],
          id <- ids,
          {{:tag, held}, ^wanted, _} <- entries[id],
          held != id,
          reduce: %{},
          do: (holds ->
                 if reaches?(holds, held, id),
                   do: holds,
                   else: Map.update(holds, id, [held], &[held | &1]))

    {order, _seen} = Enum.reduce(ids, {[], MapSet.new()}, &visit(&1, holds, &2))
    for id <- Enum.reverse(order), is_map_key(entries, id), do: id
  end

  defp reaches?(holds, from, to), do: reaches?(holds, [from], to, MapSet.new())
  defp reaches?(_holds, [], _to, _seen), do: false
  defp reaches?(_holds, [to | _], to, _seen), do: true

  defp reaches?(holds, [at | rest], to, seen) do
    if MapSet.member?(seen, at),
      do: reaches?(holds, rest, to, seen),
      else: reaches?(holds, Map.get(holds, at, []) ++ rest, to, MapSet.put(seen, at))
  end

  defp visit(id, holds, {order, seen}) do
    if MapSet.member?(seen, id) do
      {order, seen}
    else
      {order, seen} =
        Enum.reduce(Map.get(holds, id, []), {order, MapSet.put(seen, id)}, &visit(&1, holds, &2))

      {[id | order], seen}
    end
  end
end
