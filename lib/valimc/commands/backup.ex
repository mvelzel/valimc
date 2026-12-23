defmodule Valimc.Commands.Backup do
  @moduledoc "ValiMC's `/backup [list|status]` (VMC-055a; `Valimc.Storage.Backups`)."
  alias Valimc.Commands.Feedback
  alias Valimc.Commands.Parser.Tree.Node
  alias Valimc.Storage.{Backup, Backups}
  alias Valimc.Text
  alias Valimc.Text.Error

  def tree do
    node = fn path, level, children ->
      %Node{
        name: List.last(path),
        path: path,
        type: :literal,
        level: level,
        restricted: level > 0,
        command: "backup",
        children: children
      }
    end

    node.(["backup"], 4, for(name <- ~w(list status), do: node.(["backup", name], 0, [])))
  end

  def run(arguments, source) do
    case arguments[:literals] || [] do
      [] -> start(source)
      ["list"] -> list(source)
      ["status"] -> status(source)
    end
  end

  defp start(source) do
    case Backups.start(&say(source, ended(&1), &1)) do
      :ok ->
        Feedback.success(source, Text.literal("Backup started"))
        1

      {:error, :running} ->
        Error.refuse!("A backup is already running")

      {:error, :no_world} ->
        Error.refuse!("This server has no world folder to back up")
    end
  end

  defp say(source, text, {:ok, _}), do: Feedback.success(source, Text.literal(text))
  defp say(source, text, _), do: Feedback.failure(source, Text.literal(text))

  defp ended({:ok, backup}),
    do:
      "Backup #{backup["name"]} finished: #{size(backup["bytes"])}, " <>
        "#{size(backup["copied_bytes"])} new, in #{seconds(backup["milliseconds"])}"

  defp ended({:error, reason}), do: "The backup failed: #{inspect(reason)}"

  defp list(source) do
    backups = Backup.list(Backups.directory() || "")

    text =
      case backups do
        [] -> "There are no backups"
        _ -> Enum.map_join(backups, "\n", &"#{&1["name"]}  #{size(&1["bytes"])}")
      end

    Feedback.success(source, Text.literal(text), false)
    length(backups)
  end

  defp status(source) do
    text =
      case Backups.status() do
        %{running: seconds} when is_integer(seconds) ->
          "A backup has been running for #{seconds} s"

        %{last: nil} ->
          "No backup was made since the server started"

        %{last: last} ->
          ended(last)
      end

    Feedback.success(source, Text.literal(text), false)
    1
  end

  defp size(bytes) when bytes < 10_485_760, do: "#{Float.round(bytes / 1_048_576, 1)} MiB"
  defp size(bytes), do: "#{div(bytes, 1_048_576)} MiB"
  defp seconds(ms), do: "#{Float.round(ms / 1000, 1)} s"
end
