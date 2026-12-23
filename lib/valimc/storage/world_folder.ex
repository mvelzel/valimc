defmodule Valimc.Storage.WorldFolder do
  @moduledoc """
  What a world folder is and who has it open (VMC-055a).

  `session.lock` is held by the one server or tool that has the world open; the
  operating system lets go of it when that process ends, however it ends.
  `format.json` says which ValiMC format and Minecraft data version its records
  follow. Records name blocks, items and entities by the ids of that version, so a
  world of another one is refused, never misread. A change that older code would
  misread raises `format/0`, with the step that upgrades the format before it in
  `upgrade/2`. A folder without the file is format 1.
  """
  alias Valimc.Data.Version
  alias Valimc.Storage.DurableFile

  @format 1
  @lock "session.lock"
  @file_name "format.json"

  def format, do: @format

  @doc "The files that describe the folder, not the world."
  def files, do: [@lock, @file_name]

  @doc """
  Open the world at `base` for writing: lock it, and check and record its format.
  `{:ok, lock}`; the lock lasts until `close/1` or the end of the OS process.
  """
  def open(base) do
    with :ok <- File.mkdir_p(base),
         {:ok, lock} <- lock(base) do
      case ensure_format(base) do
        :ok ->
          {:ok, lock}

        error ->
          close(lock)
          error
      end
    end
  end

  def close(lock), do: Valimc.Native.unlock_file(lock)

  @doc "Lock the folder alone (`{:error, :world_in_use}` when it is open elsewhere)."
  def lock(base) do
    case Valimc.Native.lock_file(Path.join(base, @lock)) do
      {:error, :locked} -> {:error, :world_in_use}
      other -> other
    end
  end

  @doc "Run `fun` with the world at `base` open: a tool's whole work."
  def with_open(base, fun) do
    with {:ok, lock} <- open(base) do
      try do
        fun.()
      after
        close(lock)
      end
    end
  end

  defp ensure_format(base) do
    case read(base) do
      {:ok, nil} ->
        write(base)

      {:ok, recorded} ->
        with :ok <- readable(recorded), do: upgrade(base, recorded["format"])

      error ->
        error
    end
  end

  # Nothing to upgrade from yet: format 1 is the first.
  defp upgrade(_base, @format), do: :ok

  @doc "What this server writes into `format.json`, and a backup's manifest carries."
  def current do
    %{
      "format" => @format,
      "data_version" => Version.data_version(),
      "minecraft" => Version.minecraft()
    }
  end

  @doc "Whether this server reads what `recorded` (`current/0` of its writer) says."
  def readable(%{"format" => format, "data_version" => data} = recorded)
      when is_integer(format) and is_integer(data) do
    cond do
      format > @format ->
        {:error, {:newer_world_format, format, @format}}

      data != Version.data_version() ->
        {:error, {:other_minecraft_version, recorded["minecraft"]}}

      true ->
        :ok
    end
  end

  def readable(_), do: {:error, :invalid_format_file}

  defp read(base) do
    case File.read(Path.join(base, @file_name)) do
      {:ok, text} ->
        case JSON.decode(text) do
          {:ok, recorded} when is_map(recorded) -> {:ok, recorded}
          _ -> {:error, :invalid_format_file}
        end

      {:error, :enoent} ->
        {:ok, nil}

      {:error, reason} ->
        {:error, {:format_unreadable, reason}}
    end
  end

  defp write(base), do: DurableFile.write(Path.join(base, @file_name), JSON.encode!(current()))
end
