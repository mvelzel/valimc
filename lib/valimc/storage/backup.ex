defmodule Valimc.Storage.Backup do
  @moduledoc """
  A copy of a world as a crash at one instant would have left it (VMC-055a), made
  while the server runs.

  A backup is a folder `NAME/` with the world's files under `world/` and
  `backup.json`: when it was made, by which format (`WorldFolder.current/0`), and
  every file's size and SHA-256. It is written as `NAME.partial` and renamed when
  it is whole.

  The order makes it consistent. The log keeps its segments (`Log.retain/1`). Every
  other file is copied: a checkpoint is only ever replaced whole and holds only
  durable frames, so whichever version is read is no newer than the cut that
  follows. The cut (`Log.cut/1`) names one length for every segment at one instant,
  and the segments are copied up to it. Loading the copy is the recovery after a
  crash: each checkpoint, then the frames after it.

  A file unchanged since the newest backup is linked to that backup's copy. Nothing
  writes into a finished backup, and `Restore` copies out of it.
  """
  alias Valimc.Storage.{Log, WorldFolder}

  @manifest "backup.json"
  @partial ".partial"
  @chunk 1024 * 1024
  # Not the world's lasting state: a crash loses them too.
  @left_out ~w(session.lock generation.snapshot generation.scratch)

  @doc """
  Back up the running world at `base` into a new folder of `directory`. Returns
  `{:ok, manifest}` or `{:error, reason}`, which leaves nothing behind.
  """
  def run(base, directory, now \\ DateTime.utc_now()) do
    name = free_name(directory, Calendar.strftime(now, "%Y-%m-%d_%H-%M-%S"))
    partial = Path.join(directory, name <> @partial)
    started = System.monotonic_time(:millisecond)

    try do
      with :ok <- outside(base, directory),
           :ok <- File.mkdir_p(partial) do
        {files, cut_us} = copy(base, Path.join(partial, "world"), newest(directory))

        manifest =
          Map.merge(WorldFolder.current(), %{
            "name" => name,
            "created_at" => DateTime.to_iso8601(DateTime.truncate(now, :second)),
            "bytes" => files |> Map.values() |> Enum.map(& &1["size"]) |> Enum.sum(),
            "copied_bytes" =>
              Enum.sum(for {_, f} <- files, not Map.has_key?(f, "linked"), do: f["size"]),
            "milliseconds" => System.monotonic_time(:millisecond) - started,
            "cut_microseconds" => cut_us,
            "files" => Map.new(files, fn {path, f} -> {path, Map.delete(f, "linked")} end)
          })

        finish!(partial, Path.join(directory, name), manifest)
        {:ok, manifest}
      end
    rescue
      error in [File.Error, File.CopyError, File.LinkError, File.RenameError] ->
        {:error, Exception.message(error)}
    catch
      {:backup, reason} -> {:error, reason}
      :exit, reason -> {:error, {:log_unavailable, reason}}
    after
      File.rm_rf(partial)
    end
  end

  # Copying a backup into the world it copies would never end well.
  defp outside(base, directory) do
    base = Path.split(Path.expand(base))

    if List.starts_with?(Path.split(Path.expand(directory)), base),
      do: {:error, :backups_inside_world},
      else: :ok
  end

  defp free_name(directory, name) do
    [name | Enum.map(2..99, &"#{name}_#{&1}")]
    |> Enum.find(&(not File.exists?(Path.join(directory, &1)))) || throw({:backup, :no_name_left})
  end

  defp copy(base, target, previous) do
    stripes = Log.retain(base)

    try do
      log = Path.join(base, "log")

      kept =
        for path <- walk(base), not List.starts_with?(Path.split(path), Path.split(log)) do
          relative = Path.relative_to(path, base)
          {relative, copy_file(path, Path.join(target, relative), :all, previous[relative])}
        end

      started = System.monotonic_time(:microsecond)

      segments =
        case Log.cut(stripes) do
          {:ok, segments} -> segments
          {:error, reason} -> throw({:backup, reason})
        end

      cut_us = System.monotonic_time(:microsecond) - started

      logged =
        for {path, size} <- segments do
          relative = Path.relative_to(path, base)
          {relative, copy_file(path, Path.join(target, relative), size, nil)}
        end

      # A stripe that died took its promise to keep the segments with it.
      if not Enum.all?(stripes, &Process.alive?/1), do: throw({:backup, :log_restarted})
      {Map.new(kept ++ logged), cut_us}
    after
      Log.release(stripes)
    end
  end

  defp walk(directory) do
    directory
    |> File.ls!()
    |> Enum.reject(&(&1 in @left_out or Path.extname(&1) == ".tmp"))
    |> Enum.sort()
    |> Enum.flat_map(fn name ->
      path = Path.join(directory, name)

      case File.lstat!(path) do
        %{type: :directory} -> walk(path)
        %{type: :regular} -> [path]
        # Vanilla worlds hold none, and following one could leave the world.
        _ -> []
      end
    end)
  end

  # The file as it is once opened: a rename over it afterwards changes nothing here.
  defp copy_file(path, target, limit, previous) do
    File.mkdir_p!(Path.dirname(target))
    from = open!(path, [:read])

    try do
      {:ok, info} = :file.read_file_info(from, time: :posix)
      stat = %{"inode" => elem(info, 11), "modified" => elem(info, 5)}
      size = if limit == :all, do: elem(info, 1), else: limit

      if link?(previous, stat, size) do
        File.ln!(previous.path, target)
        Map.merge(previous.file, %{"linked" => true})
      else
        to = open!(target, [:write, :exclusive])

        try do
          hash = stream(from, to, size, :crypto.hash_init(:sha256), path)
          :ok = :file.datasync(to)
          Map.merge(stat, %{"size" => size, "sha256" => Base.encode16(hash, case: :lower)})
        after
          :file.close(to)
        end
      end
    after
      :file.close(from)
    end
  end

  # A file replaced twice within the clock's second could look unchanged, so one
  # as young as the backup that holds it is copied again.
  defp link?(nil, _stat, _size), do: false

  defp link?(%{file: file, before: before}, stat, size) do
    file["inode"] == stat["inode"] and file["modified"] == stat["modified"] and
      file["size"] == size and stat["modified"] < before - 2
  end

  defp open!(path, modes) do
    case :file.open(path, [:raw, :binary | modes]) do
      {:ok, file} -> file
      {:error, reason} -> raise File.Error, reason: reason, action: "open", path: path
    end
  end

  defp stream(_from, _to, 0, hash, _path), do: :crypto.hash_final(hash)

  defp stream(from, to, left, hash, path) do
    with {:ok, bytes} <- :file.read(from, min(left, @chunk)),
         :ok <- :file.write(to, bytes) do
      stream(from, to, left - byte_size(bytes), :crypto.hash_update(hash, bytes), path)
    else
      :eof -> raise File.Error, reason: :eio, action: "read to its end", path: path
      {:error, reason} -> raise File.Error, reason: reason, action: "copy", path: path
    end
  end

  defp finish!(partial, final, manifest) do
    path = Path.join(partial, @manifest)

    with :ok <- Valimc.Storage.DurableFile.write(path, JSON.encode!(manifest)),
         :ok <- sync_directories(partial),
         :ok <- File.rename(partial, final),
         :ok <- Valimc.Native.fsync_dir(Path.dirname(final)) do
      :ok
    else
      {:error, reason} -> throw({:backup, reason})
    end
  end

  @doc false
  def sync_directories(directory) do
    for name <- File.ls!(directory),
        path = Path.join(directory, name),
        File.dir?(path),
        do: sync_directories(path)

    Valimc.Native.fsync_dir(directory)
  end

  @doc "The finished backups of `directory`, newest first, without their file lists."
  def list(directory) do
    case File.ls(directory) do
      {:ok, names} ->
        for name <- Enum.sort(names, :desc),
            {:ok, manifest} <- [read(Path.join(directory, name))],
            do: Map.delete(manifest, "files")

      _ ->
        []
    end
  end

  @doc "A backup's manifest: `{:ok, manifest}` or `{:error, reason}`."
  def read(backup) do
    with {:ok, text} <- File.read(Path.join(backup, @manifest)),
         {:ok, %{"files" => files, "name" => name} = manifest}
         when is_map(files) and is_binary(name) <- JSON.decode(text) do
      {:ok, manifest}
    else
      {:error, reason} when is_atom(reason) -> {:error, {:backup_unreadable, reason}}
      _ -> {:error, :invalid_backup}
    end
  end

  @doc "Delete all but the newest `keep` backups; returns the deleted names."
  def prune(directory, keep) when keep > 0 do
    for %{"name" => name} <- Enum.drop(list(directory), keep),
        path = Path.join(directory, name),
        # Only what this module wrote, under the name it wrote it.
        match?({:ok, %{"name" => ^name}}, read(path)),
        {:ok, _} <- [File.rm_rf(path)],
        do: name
  end

  defp newest(directory) do
    with [%{"name" => name} | _] <- list(directory),
         {:ok, manifest} <- read(Path.join(directory, name)),
         {:ok, made, _} <- DateTime.from_iso8601(manifest["created_at"]) do
      world = Path.join([directory, name, "world"])

      Map.new(manifest["files"], fn {relative, file} ->
        {relative,
         %{file: file, path: Path.join(world, relative), before: DateTime.to_unix(made)}}
      end)
    else
      _ -> %{}
    end
  end
end
