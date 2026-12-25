defmodule Valimc.Storage.SavedBiomes do
  @moduledoc """
  The biomes a world's saved chunks name (VMC-008c5). A biome's network id is its place in
  the registry of the world's packs, so it moves when a pack comes or goes. Saved chunks
  hold the biome's place in the world's own list instead: vanilla's biomes in vanilla's
  order, then those of packs in the order the world met them. The list only grows and is
  kept in `biomes.json` of the world folder from the first biome of a pack on.

  A biome that is no longer there is plains, as in a chunk vanilla loads. It is saved
  as plains once its chunk is saved again.
  """
  require Logger
  alias Valimc.Data.{Registries, Tags}
  alias Valimc.Native
  alias Valimc.Storage.DurableFile

  @registry "minecraft:worldgen/biome"
  @plains "minecraft:plains"

  @doc "Reads the list of the world at `base` (nil without a folder), adds the biomes in force and puts it to use."
  def open!(base) do
    names = Registries.names(Tags.current(), @registry)
    listed = read!(base)
    saved = listed ++ (names -- listed)

    if saved != listed and base != nil,
      do: :ok = DurableFile.write(path(base), JSON.encode!(saved) <> "\n")

    case saved -- names do
      [] -> :ok
      gone -> Logger.warning("Biomes that are gone become plains: #{Enum.join(gone, ", ")}")
    end

    {saved_ids, live_ids} = ids(saved, names)
    :ok = Native.set_saved_biomes(saved_ids, live_ids)
  end

  @doc "The saved id of each of `names`, and the network id of each of `saved`; none where they are the same."
  def ids(names, names), do: {[], []}

  def ids(saved, names) do
    places = saved |> Enum.with_index() |> Map.new()
    live = names |> Enum.with_index() |> Map.new()
    plains = Map.fetch!(live, @plains)
    {Enum.map(names, &Map.fetch!(places, &1)), Enum.map(saved, &Map.get(live, &1, plains))}
  end

  defp read!(nil), do: Registries.vanilla(@registry)

  defp read!(base) do
    with {:ok, text} <- File.read(path(base)),
         {:ok, [_ | _] = names} <- JSON.decode(text) do
      names
    else
      {:error, :enoent} -> Registries.vanilla(@registry)
      reason -> raise "Cannot read #{path(base)}: #{inspect(reason)}"
    end
  end

  defp path(base), do: Path.join(base, "biomes.json")
end
