defmodule Valimc.Data.Registries do
  @moduledoc """
  The registries a client is told of when it joins: vanilla's
  (`priv/protocol/registries.json`), or what a world's data packs make of them
  (VMC-008c1). An element's network id is its place in its registry.

  They are read when the world starts and `/reload` leaves them, as in vanilla. What
  packs change is a part of the tags in force (`Valimc.Data.Tags`), under
  `:registries`, so that whatever is made for given tags is made for the registries
  their entries are of. Only a registry that a pack changes is in there:

      %{names: names in the order of their ids, ids: %{name => id},
        elements: %{name => %{tag: tag, facts: terms}}}

  the elements being those out of packs, as `Valimc.Protocol.RegistryFormats` gives
  them and the same as plain terms; the others are vanilla's own.
  """
  use Valimc.Data.Facts, file: "protocol/registries.json", as: :vanilla
  use Valimc.Data.Facts, file: "worldgen/structures.json", as: :structures_file
  use Valimc.Data.Facts, file: "worldgen/carvers.json", as: :carvers_file
  use Valimc.Data.Facts, file: "worldgen/placed_features.json", as: :placed_file
  alias Valimc.Data.{BuiltinRegistries, Tags}

  # No client is told of these, but elements name them.
  @unsent %{
    "minecraft:worldgen/structure" => @structures_file |> Map.keys() |> Enum.sort(),
    "minecraft:worldgen/carver" => @carvers_file |> Map.keys() |> Enum.sort(),
    "minecraft:worldgen/placed_feature" => @placed_file |> Map.keys() |> Enum.sort()
  }
  @known Map.merge(@vanilla, @unsent)
  @ids Map.new(@known, fn {registry, names} ->
         {registry, names |> Enum.with_index() |> Map.new()}
       end)
  @tuples Map.new(@known, fn {registry, names} -> {registry, List.to_tuple(names)} end)
  @own 1_000_000
  @sent Enum.sort(Map.keys(@vanilla))

  @doc "The registries sent to a client, by name."
  def sent, do: @sent

  @doc "Those of the server's own that elements of others name."
  def unsent, do: Map.keys(@unsent)

  @doc "Vanilla's names of `registry` in the order of their ids; nil for one that is not here."
  def vanilla(registry), do: @known[registry]

  @doc "The names of `registry` in the order of their ids."
  def names(tags, registry) do
    case tags do
      %{registries: %{^registry => %{names: names}}} -> names
      _ -> Map.fetch!(@known, registry)
    end
  end

  @doc "The elements of `registry` that packs have, by name."
  def elements(tags, registry) do
    case tags do
      %{registries: %{^registry => %{elements: elements}}} -> elements
      _ -> %{}
    end
  end

  @doc "Whether a pack changes `registry`."
  def changed?(tags, registry),
    do: match?(%{registries: %{^registry => _}}, tags)

  @doc "The id of the element `name` of `registry`, or nil."
  def id(tags \\ Tags.current(), registry, name) do
    case tags do
      %{registries: %{^registry => %{ids: ids}}} -> ids[name]
      _ -> @ids[registry][name]
    end
  end

  @doc "The name of the element `id` of `registry`, or nil."
  def name(tags \\ Tags.current(), registry, id) do
    names =
      case tags do
        %{registries: %{^registry => %{tuple: names}}} -> names
        _ -> @tuples[registry] || {}
      end

    if is_integer(id) and id >= 0 and id < tuple_size(names), do: elem(names, id)
  end

  @doc """
  What facts call the sound an element names: a registry's by its name, one a pack
  wrote in place (`%{"sound_id" => name, "range" => blocks}`) by its name and, where it
  has one, its range behind a space.
  """
  def sound(name) when is_binary(name), do: name
  def sound(%{"sound_id" => name, "range" => range}), do: "#{name} #{range}"
  def sound(%{"sound_id" => name}), do: name

  @doc """
  The sounds that packs wrote in their elements and no registry has, as `sound/1`
  calls them, with numbers above every registry's id.
  """
  def own_sounds(%{registries: registries}) do
    for({_, %{elements: elements}} <- registries, {_, e} <- elements, do: written(e.facts))
    |> List.flatten()
    |> Enum.uniq()
    |> Enum.reject(&BuiltinRegistries.id("minecraft:sound_event", &1))
    |> Enum.sort()
    |> Enum.with_index(@own)
    |> Map.new()
  end

  def own_sounds(_tags), do: %{}

  defp written(%{"sound_id" => name} = sound) when is_binary(name), do: [sound(sound)]
  defp written(%{} = map), do: map |> Map.values() |> Enum.map(&written/1)
  defp written(list) when is_list(list), do: Enum.map(list, &written/1)
  defp written(_other), do: []

  @doc "One registry as packs make it: all its names in order, and the packs' elements."
  def registry(names, elements \\ %{}) do
    %{
      names: names,
      tuple: List.to_tuple(names),
      ids: names |> Enum.with_index() |> Map.new(),
      elements: elements
    }
  end
end
