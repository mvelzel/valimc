defmodule Valimc.BackupTest do
  use ExUnit.Case, async: true
  alias Valimc.Storage.{Backup, Checkpoint, Log, RegionLog, Restore, WorldFolder}

  setup do
    root = Path.join(System.tmp_dir!(), "valimc-backup-#{System.unique_integer([:positive])}")
    base = Path.join(root, "world")
    File.mkdir_p!(base)
    on_exit(fn -> File.rm_rf(root) end)
    %{base: base, backups: Path.join(root, "backups"), root: root}
  end

  # One owner per stripe.
  defp owners do
    Enum.map(0..(Log.stripes() - 1), fn n ->
      Enum.find_value(0..1000, fn x ->
        owner = {:region, :overworld, {x, 0}}
        if Log.stripe(owner) == n, do: owner
      end)
    end)
  end

  # Writes 1, 2, 3, … in turn to owners on different stripes, each only once the
  # one before is durable, checkpointing as it goes: any instant of the world
  # holds 1..n without a gap.
  defp writer(base, test) do
    padding = :binary.copy(<<7>>, 100_000)
    owners = List.to_tuple(owners())
    write(base, test, owners, padding, 1, %{})
  end

  defp write(base, test, owners, padding, k, held) do
    owner = elem(owners, rem(k, tuple_size(owners)))
    {seq, numbers} = Map.get(held, owner, {0, []})
    seq = seq + 1
    Log.commit_group(base, owner, [{owner, seq, :erlang.term_to_binary({k, padding})}], self())
    assert_receive {:storage_durable, [{^owner, ^seq}]}, 5_000
    numbers = [k | numbers]

    if rem(seq, 5) == 0 do
      :ok = Checkpoint.write(Checkpoint.path(base, owner), seq, %{numbers: numbers})
      Log.covered(base, owner, seq)
    end

    if k == 400, do: send(test, :warm)

    receive do
      {:stop, from} -> send(from, {:wrote, k})
    after
      0 -> write(base, test, owners, padding, k + 1, Map.put(held, owner, {seq, numbers}))
    end
  end

  # What a load of `base` finds: each checkpoint and the frames after it.
  defp numbers(base) do
    logged =
      for n <- 0..(Log.stripes() - 1),
          {:ok, %{frames: frames}} = RegionLog.read(Log.dir(base, n)),
          %{ops: ops} <- frames,
          {:frame, owner, seq, frame} <- ops,
          do: {owner, seq, elem(:erlang.binary_to_term(frame), 0)}

    for owner <- owners(),
        {seq, kept} = checkpoint(base, owner),
        k <- kept ++ for({^owner, s, k} <- logged, s > seq, do: k),
        do: k
  end

  defp checkpoint(base, owner) do
    case Checkpoint.read(Checkpoint.path(base, owner)) do
      {:ok, nil} -> {0, []}
      {:ok, %{seq: seq, records: %{numbers: numbers}}} -> {seq, numbers}
    end
  end

  test "a backup under load is one instant of the world, whatever is pruned meanwhile", ctx do
    test = self()
    pid = spawn_link(fn -> writer(ctx.base, test) end)
    assert_receive :warm, 30_000

    names =
      for _ <- 1..4 do
        {:ok, manifest} = Backup.run(ctx.base, ctx.backups)
        manifest["name"]
      end

    send(pid, {:stop, self()})
    assert_receive {:wrote, total}, 5_000

    counts =
      for name <- names do
        found = Enum.sort(numbers(Path.join([ctx.backups, name, "world"])))
        assert found == Enum.to_list(1..length(found))
        length(found)
      end

    assert counts == Enum.sort(counts) and hd(counts) >= 400 and List.last(counts) <= total
    # The live log went on pruning: 100 KB a write would be hundreds of segments.
    segments = Path.wildcard(Path.join([ctx.base, "log", "*", "log.*"]))
    assert length(segments) <= 4 * Log.stripes()
  end

  test "a cut holds every stripe until the last has answered", ctx do
    [first | _] = owners = owners()
    for owner <- owners, do: commit(ctx.base, owner, 1)
    stripes = Log.retain(ctx.base)
    last = List.last(stripes)
    :sys.suspend(last)
    test = self()

    cutter =
      spawn_link(fn ->
        send(test, {:cut, Log.cut(stripes)})
      end)

    # The first stripe has told its size once it no longer answers.
    wait_until(fn -> stands_still?(hd(stripes)) end)
    before = File.stat!(segment(ctx.base, 0)).size
    Log.commit_group(ctx.base, first, [{first, 2, "late"}], self())
    refute_receive {:storage_durable, [{^first, 2}]}, 100

    :sys.resume(last)
    assert_receive {:cut, {:ok, files}}, 5_000
    assert_receive {:storage_durable, [{^first, 2}]}, 5_000
    assert {_, ^before} = List.keyfind(files, segment(ctx.base, 0), 0)
    assert length(files) == Log.stripes()
    refute Process.alive?(cutter)
  end

  test "segments stay while a backup holds them and go when it lets go or dies", ctx do
    [owner | _] = owners()
    test = self()

    holder =
      spawn(fn ->
        Log.retain(ctx.base)
        send(test, :held)
        Process.sleep(:infinity)
      end)

    assert_receive :held, 5_000
    # Three segments' worth, all of it covered by a checkpoint.
    for seq <- 1..13, do: commit(ctx.base, owner, seq, 1_000_000)
    :ok = Checkpoint.write(Checkpoint.path(ctx.base, owner), 13, %{numbers: []})
    Log.covered(ctx.base, owner, 13)
    Log.sync(ctx.base, owner)
    segments = fn -> length(File.ls!(Log.dir(ctx.base, 0))) end
    assert segments.() >= 3

    Process.exit(holder, :kill)
    wait_until(fn -> segments.() == 1 end)
  end

  defp commit(base, owner, seq, bytes \\ 10) do
    Log.commit_group(base, owner, [{owner, seq, :binary.copy("x", bytes)}], self())
    assert_receive {:storage_durable, [{^owner, ^seq}]}, 5_000
  end

  defp segment(base, n),
    do: List.last(Enum.sort(Path.wildcard(Path.join(Log.dir(base, n), "log.*"))))

  # Waiting inside a callback, not in its loop.
  defp stands_still?(pid) do
    {:current_stacktrace, stack} = Process.info(pid, :current_stacktrace)
    match?([{Valimc.Storage.Log, :handle_info, 2, _} | _], stack)
  end

  defp wait_until(fun, left \\ 500) do
    cond do
      fun.() -> :ok
      left == 0 -> flunk("waited too long")
      true -> Process.sleep(10) && wait_until(fun, left - 1)
    end
  end

  test "an unchanged file is linked to the backup before it; a changed one is copied", ctx do
    for name <- ~w(old.vmc new.vmc), do: File.write!(Path.join(ctx.base, name), name)
    long_ago = System.os_time(:second) - 100
    for name <- ~w(old.vmc new.vmc), do: File.touch!(Path.join(ctx.base, name), long_ago)
    {:ok, first} = Backup.run(ctx.base, ctx.backups)
    File.write!(Path.join(ctx.base, "new.vmc"), "NEW.vmc")
    {:ok, second} = Backup.run(ctx.base, ctx.backups)
    file = &Path.join([ctx.backups, &1["name"], "world", &2])
    assert File.stat!(file.(first, "old.vmc")).inode == File.stat!(file.(second, "old.vmc")).inode
    assert File.read!(file.(first, "new.vmc")) == "new.vmc"
    assert File.read!(file.(second, "new.vmc")) == "NEW.vmc"

    # Deleting the older one leaves the newer whole.
    assert Backup.prune(ctx.backups, 1) == [first["name"]]

    assert {:ok, %{replaced: nil}} =
             Restore.run(
               Path.dirname(Path.dirname(file.(second, "x"))),
               Path.join(ctx.root, "again")
             )

    assert File.read!(Path.join([ctx.root, "again", "old.vmc"])) == "old.vmc"
  end

  test "a restore replaces nothing unless every byte is right and nobody has the world open",
       ctx do
    File.write!(Path.join(ctx.base, "settings.json"), "one")
    {:ok, %{"name" => name}} = Backup.run(ctx.base, ctx.backups)
    backup = Path.join(ctx.backups, name)
    File.write!(Path.join(ctx.base, "settings.json"), "two")

    {:ok, lock} = WorldFolder.open(ctx.base)
    assert {:error, :world_in_use} = WorldFolder.open(ctx.base)
    assert {:error, :world_in_use} = Restore.run(backup, ctx.base)
    WorldFolder.close(lock)

    saved = Path.join([backup, "world", "settings.json"])
    File.write!(saved, "0ne")
    assert {:error, {:damaged_backup, "settings.json"}} = Restore.run(backup, ctx.base)
    assert File.read!(Path.join(ctx.base, "settings.json")) == "two"
    File.write!(saved, "one")

    assert {:ok, %{replaced: replaced}} = Restore.run(backup, ctx.base)
    assert File.read!(Path.join(ctx.base, "settings.json")) == "one"
    assert File.read!(Path.join(replaced, "settings.json")) == "two"

    assert Enum.sort(File.ls!(ctx.root)) ==
             Enum.sort(["backups", "world", Path.basename(replaced)])
  end

  test "a failed backup leaves nothing, and one inside the world is refused", ctx do
    assert {:error, :backups_inside_world} = Backup.run(ctx.base, Path.join(ctx.base, "backups"))
    unreadable = Path.join(ctx.base, "secret.json")
    File.write!(unreadable, "x")
    File.chmod!(unreadable, 0o000)
    assert {:error, message} = Backup.run(ctx.base, ctx.backups)
    assert message =~ "secret.json"
    assert File.ls!(ctx.backups) == []
  end

  test "a world of another format or Minecraft version is refused, not misread", ctx do
    {:ok, lock} = WorldFolder.open(ctx.base)
    WorldFolder.close(lock)
    path = Path.join(ctx.base, "format.json")
    recorded = JSON.decode!(File.read!(path))

    File.write!(path, JSON.encode!(%{recorded | "format" => recorded["format"] + 1}))
    assert {:error, {:newer_world_format, _, _}} = WorldFolder.open(ctx.base)

    File.write!(path, JSON.encode!(%{recorded | "data_version" => 4000, "minecraft" => "1.21"}))
    assert {:error, {:other_minecraft_version, "1.21"}} = WorldFolder.open(ctx.base)

    File.write!(path, JSON.encode!(recorded))
    assert {:ok, lock} = WorldFolder.open(ctx.base)
    WorldFolder.close(lock)
  end
end
