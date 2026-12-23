defmodule Valimc.Storage.Restore do
  @moduledoc """
  Put a backup (`Valimc.Storage.Backup`) in a world's place (VMC-055a), with the
  server stopped:

      mix valimc.restore BACKUP WORLD
      bin/valimc eval 'Valimc.Storage.Restore.cli(["BACKUP", "WORLD"])'

  Every file is checked against the backup's digests while it is copied beside
  the world; only a whole, checked copy takes its place. The world it replaces
  stays beside it as `WORLD.replaced-TIME` for the operator to delete.
  """
  alias Valimc.Storage.{Backup, WorldFolder}

  @doc "`{:ok, %{files:, bytes:, replaced: path | nil}}` or `{:error, reason}`."
  def run(backup, world, now \\ DateTime.utc_now()) do
    incoming = world <> ".restoring"

    with {:ok, manifest} <- Backup.read(backup),
         :ok <- WorldFolder.readable(manifest),
         {:ok, lock} <- existing_lock(world) do
      try do
        with :ok <- copy(manifest, Path.join(backup, "world"), incoming),
             :ok <- Backup.sync_directories(incoming),
             {:ok, replaced} <- set_aside(world, now),
             :ok <- File.rename(incoming, world),
             :ok <- Valimc.Native.fsync_dir(Path.dirname(world)) do
          {:ok,
           %{files: map_size(manifest["files"]), bytes: manifest["bytes"], replaced: replaced}}
        end
      after
        File.rm_rf(incoming)
        if lock, do: WorldFolder.close(lock)
      end
    end
  end

  defp existing_lock(world) do
    if File.dir?(world), do: WorldFolder.lock(world), else: {:ok, nil}
  end

  defp copy(manifest, from, incoming) do
    File.rm_rf!(incoming)
    File.mkdir_p!(incoming)

    manifest["files"]
    |> Task.async_stream(
      fn {relative, file} -> copy_file(from, incoming, relative, file) end,
      ordered: false,
      timeout: :infinity
    )
    |> Enum.find_value(:ok, fn {:ok, result} -> if result != :ok, do: result end)
  end

  defp copy_file(from, incoming, relative, %{"size" => size, "sha256" => sha256}) do
    # The manifest is data: a path that leaves the folder is not a world's file.
    with {:ok, relative} <- Path.safe_relative(relative),
         target = Path.join(incoming, relative),
         :ok <- File.mkdir_p(Path.dirname(target)),
         {:ok, ^size} <- File.copy(Path.join(from, relative), target),
         ^sha256 <- digest(target),
         {:ok, file} <- :file.open(target, [:raw, :read, :write]),
         :ok <- :file.sync(file),
         do: :file.close(file),
         else: (_ -> {:error, {:damaged_backup, relative}})
  end

  defp copy_file(_, _, relative, _), do: {:error, {:damaged_backup, relative}}

  defp digest(path) do
    path
    |> File.stream!(1024 * 1024)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  defp set_aside(world, now) do
    if File.dir?(world) do
      replaced = "#{world}.replaced-#{Calendar.strftime(now, "%Y-%m-%d_%H-%M-%S")}"
      with :ok <- File.rename(world, replaced), do: {:ok, replaced}
    else
      {:ok, nil}
    end
  end

  def cli([backup, world]) do
    case run(Path.expand(backup), Path.expand(world)) do
      {:ok, report} ->
        IO.puts("Restored #{report.files} files, #{div(report.bytes, 1_048_576)} MiB")
        if report.replaced, do: IO.puts("The world it replaced: #{report.replaced}")

      {:error, reason} ->
        IO.puts(:stderr, "Restore failed, nothing was replaced: #{inspect(reason)}")
        System.halt(1)
    end
  end

  def cli(_) do
    IO.puts(:stderr, "usage: Valimc.Storage.Restore.cli([backup, world])")
    System.halt(2)
  end
end
