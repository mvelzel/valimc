defmodule Valimc.World.Maps.MapFiles do
  @moduledoc """
  Maps on disk (VMC-051d1), in vanilla's own form: one file per map
  (`{data: {…}, DataVersion}`) and `last_id.dat`, the last id given out, in
  the world's `maps` folder. An import and an export copy them.
  """
  alias Valimc.Data.NBT
  alias Valimc.Storage.{DataFix, DurableFile, Schema}
  alias Valimc.World.Maps.MapData

  @last "last_id.dat"
  @vanilla "data/minecraft/maps"

  @doc "The folder of the maps of the ValiMC world at `base`; nil without one."
  def dir(nil), do: nil
  def dir(base), do: Path.join(base, "maps")

  @doc "The map `id` in `dir`: `{:ok, map}`, `:none` or `{:error, reason}`."
  def read(nil, _id), do: :none

  def read(dir, id) do
    path = path(dir, id)

    case File.read(path) do
      {:error, :enoent} -> :none
      {:error, reason} -> {:error, {path, reason}}
      {:ok, bytes} -> decode(path, bytes)
    end
  end

  defp decode(path, bytes) do
    with {:ok, tag} <- data(bytes), {:ok, map} <- MapData.from_tag(tag) do
      {:ok, map}
    else
      :error -> {:error, {path, :invalid_map}}
      {:error, reason} -> {:error, {path, reason}}
    end
  end

  def write(dir, id, map), do: write_data(path(dir, id), MapData.to_tag(map))

  @doc "`tag` in the file `path` as vanilla saves data, and back: `{:ok, tag}` or an error."
  def write_data(path, tag), do: DurableFile.write(path, encode(tag))
  def read_data(path), do: with({:ok, bytes} <- File.read(path), do: data(bytes))

  @doc "The last id given out in `dir`, -1 before the first."
  def last_id(nil), do: -1

  def last_id(dir) do
    with {:ok, bytes} <- File.read(Path.join(dir, @last)),
         {:ok, {:compound, fields}} <- data(bytes),
         last when is_integer(last) <- NBT.to_integer(fields["map"], 32) do
      last
    else
      # Never an id a file already has.
      _ -> dir |> ids() |> Enum.max(fn -> -1 end)
    end
  end

  def write_last_id(dir, id),
    do: DurableFile.write(Path.join(dir, @last), encode({:compound, %{"map" => {:int, id}}}))

  @doc "The ids of the maps in `dir`."
  def ids(dir) do
    for path <- Path.wildcard(Path.join(dir, "*.dat")),
        {id, ""} <- [Integer.parse(Path.basename(path, ".dat"))],
        do: id
  end

  defp path(dir, id), do: Path.join(dir, "#{id}.dat")

  defp data(bytes) do
    with {:ok, root} <- NBT.read_compressed(bytes, :gzip),
         {:ok, _} <- DataFix.readable(:data, root),
         {:compound, %{"data" => {:compound, _} = data}} <- root do
      {:ok, data}
    else
      {:error, reason} -> {:error, reason}
      _ -> :error
    end
  end

  defp encode(tag) do
    root = %{"data" => tag, "DataVersion" => {:int, Schema.data_version()}}
    NBT.write_compressed({:compound, root}, :gzip)
  end

  @doc "The maps' directory in a vanilla world."
  def vanilla_path, do: @vanilla

  @doc """
  Takes the maps of the vanilla world at `source` into the ValiMC world at
  `base`. One that does not read is left out, as vanilla leaves it blank.
  """
  def import_files(source, base) do
    from = Path.join(source, @vanilla)
    to = dir(base)

    with :ok <- each(ids(from), &import_map(from, to, &1)) do
      last = last_id(from)
      if last >= 0, do: write_last_id(to, last), else: :ok
    end
  end

  defp import_map(from, to, id) do
    case read(from, id) do
      {:ok, map} -> write(to, id, map)
      _ -> :ok
    end
  end

  @doc "Writes the maps of the ValiMC world at `base` where vanilla keeps them in `destination`."
  def export_files(base, destination) do
    to = Path.join(destination, @vanilla)

    from = dir(base)

    for name <- [@last | Enum.map(ids(from), &"#{&1}.dat")],
        path = Path.join(from, name),
        File.exists?(path) do
      File.mkdir_p!(to)
      File.cp!(path, Path.join(to, name))
    end

    :ok
  end

  defp each(list, fun) do
    Enum.reduce_while(list, :ok, fn item, :ok ->
      case fun.(item) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end
end
