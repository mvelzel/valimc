defmodule Valimc.World.ScheduledEvents do
  @moduledoc """
  The file of what `/schedule` put off (VMC-053r1), in vanilla's own form
  (`TimerQueue.Packed`): events `{time, id}` in their order, a function's ID or
  `#` and a tag's. `Valimc.Commands.GameLoop` holds them while the world runs.

  The times are game times, which an import and an export take along.
  """
  alias Valimc.Data.NBT
  alias Valimc.Storage.{DataFix, DurableFile, Schema}

  @vanilla "data/minecraft/scheduled_events.dat"

  @doc "The file in the ValiMC world at `base`."
  def path(base), do: Path.join(base, "scheduled_events.dat")

  @doc "The file's path in a vanilla world."
  def vanilla_path, do: @vanilla

  @doc "The events of a file, none without one."
  def read(path) do
    with {:ok, bytes} <- File.read(path),
         {:ok, root} <- NBT.read_compressed(bytes, :gzip),
         {:ok, _} <- DataFix.readable(:data, root),
         {:compound, %{"data" => {:compound, %{"events" => {:list, _} = events}}}} <- root do
      {:ok, for(tag <- NBT.items(events), event = event(tag), do: event)}
    else
      {:error, :enoent} -> {:ok, []}
      {:error, reason} -> {:error, {path, reason}}
      _ -> {:error, {path, :invalid_scheduled_events}}
    end
  end

  defp event({:compound, %{"trigger_time" => time, "callback" => {:compound, callback}}}) do
    with %{"type" => {:string, type}, "id" => {:string, id}} <- callback,
         time when time != nil <- NBT.to_integer(time, 64) do
      case type do
        "minecraft:function_tag" -> {time, "#" <> id}
        "minecraft:function" -> {time, id}
        _ -> nil
      end
    else
      _ -> nil
    end
  end

  defp event(_tag), do: nil

  @doc "Takes the events of the vanilla world at `source` into the new ValiMC world at `base`."
  def import_file(source, base), do: copy(Path.join(source, @vanilla), path(base))

  @doc "Writes the events of the ValiMC world at `base` where vanilla keeps them in `destination`."
  def export_file(base, destination), do: copy(path(base), Path.join(destination, @vanilla))

  defp copy(from, to) do
    case read(from) do
      {:ok, []} ->
        :ok

      {:ok, events} ->
        File.mkdir_p!(Path.dirname(to))
        write(to, events)

      error ->
        error
    end
  end

  @doc "Writes the events."
  def write(path, events) do
    root =
      {:compound,
       %{
         "data" => {:compound, %{"events" => NBT.list(Enum.map(events, &tag/1))}},
         "DataVersion" => {:int, Schema.data_version()}
       }}

    DurableFile.write(path, NBT.write_compressed(root, :gzip))
  end

  defp tag({time, id}) do
    {type, function} =
      case id do
        "#" <> tag -> {"minecraft:function_tag", tag}
        _ -> {"minecraft:function", id}
      end

    {:compound,
     %{
       "trigger_time" => {:long, time},
       "id" => {:string, id},
       "callback" => {:compound, %{"type" => {:string, type}, "id" => {:string, function}}}
     }}
  end
end
