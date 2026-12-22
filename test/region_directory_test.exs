defmodule Valimc.RegionDirectoryTest do
  use ExUnit.Case, async: false
  alias Valimc.World.Directory

  setup do
    n = rem(System.unique_integer([:positive]), 10_000)
    keys = [{780, n}, {781, n}]

    on_exit(fn ->
      for key <- keys,
          {pid, _} <- Valimc.TestWorld.registered(key),
          do: DynamicSupervisor.terminate_child(Valimc.RegionSupervisor, pid)
    end)

    %{key: hd(keys), other: List.last(keys)}
  end

  test "ready routing and item observations work while the cold directory is suspended", ctx do
    assert {:ok, {pid, epoch} = owner} = Valimc.TestWorld.owner(ctx.key)
    size = Valimc.Data.Grid.region_size() * 16
    position = {elem(ctx.key, 0) * size, 64, elem(ctx.key, 1) * size}
    assert :ok = Valimc.TestBlocks.set(position, 1)
    {^pid, _, %{publication: table}} = Valimc.TestWorld.lookup(ctx.key)
    assert_raise ArgumentError, fn -> :ets.insert(Valimc.RegionRoutes, {:bad, self()}) end
    :sys.suspend(Directory)

    try do
      assert Valimc.TestWorld.region(ctx.key) == {:ok, pid}
      assert Valimc.TestWorld.owner(ctx.key) == {:ok, {pid, epoch}}
      assert Valimc.TestWorld.existing_owner(ctx.key) == {:ok, owner}

      assert Valimc.TestWorld.item_snapshot(ctx.key) ==
               Valimc.Entity.Publication.source(table, :items)

      assert Valimc.TestBlocks.get(position) == 1
      assert :ok = Valimc.TestBlocks.set(position, 0)
      assert Valimc.TestWorld.existing_owner(ctx.other) == {:error, {:retry, :region_unavailable}}
      assert Valimc.TestWorld.item_snapshot(ctx.other) == %{}
      assert Valimc.TestWorld.registered(ctx.other) == []
    after
      :sys.resume(Directory)
    end
  end

  test "replacement before old DOWN fences late monitor messages and publications", ctx do
    assert {:ok, {old, _}} = Valimc.TestWorld.owner(ctx.key)

    [{_, ^old, old_token, old_monitor, _}] =
      :ets.lookup(Valimc.RegionRoutes, Valimc.TestWorld.section(ctx.key))

    :sys.suspend(Directory)

    try do
      request = :gen_server.send_request(Directory, {:admit, Valimc.TestWorld.section(ctx.key)})
      assert :ok = DynamicSupervisor.terminate_child(Valimc.RegionSupervisor, old)
      await_name_release(ctx.key)
      :sys.resume(Directory)
      assert {:reply, {:ok, pid}} = :gen_server.wait_response(request, 1000)
      assert pid != old
      assert {:ok, {^pid, epoch}} = Valimc.TestWorld.owner(ctx.key)
      {^pid, token, publication} = Valimc.TestWorld.lookup(ctx.key)
      assert token != old_token
      send(Directory, {:DOWN, old_monitor, :process, old, :normal})
      assert Valimc.TestWorld.admit(ctx.key) == {:ok, pid}

      parent = self()

      :sys.replace_state(pid, fn state ->
        send(
          parent,
          {:stale, Directory.publish(Valimc.TestWorld.section(ctx.key), old_token, publication)}
        )

        send(
          parent,
          {:replay, Directory.publish(Valimc.TestWorld.section(ctx.key), token, publication)}
        )

        state
      end)

      assert_receive {:stale, {:error, :stale_admission}}
      assert_receive {:replay, {:error, :stale_admission}}
      assert Valimc.TestWorld.existing_owner(ctx.key) == {:ok, {pid, epoch}}
    after
      :sys.resume(Directory)
    end
  end

  test "capacity rejects cold starts while existing routes remain usable", ctx do
    assert {:ok, owner} = Valimc.TestWorld.owner(ctx.key)
    limit = Valimc.config(:max_regions)
    Application.put_env(:valimc, :max_regions, :ets.info(Valimc.RegionRoutes, :size))

    try do
      assert Valimc.TestWorld.region(ctx.other) == {:error, {:retry, :max_children}}
      assert Valimc.TestWorld.lookup(ctx.other) == nil
      assert Valimc.TestWorld.registered(ctx.other) == []
      assert Valimc.TestWorld.existing_owner(ctx.key) == {:ok, owner}

      assert {:error, :invalid_publication} =
               Directory.publish(Valimc.TestWorld.section(ctx.key), make_ref(), %{
                 epoch: make_ref(),
                 items: :bad
               })

      assert Process.alive?(Process.whereis(Directory))
    after
      Application.put_env(:valimc, :max_regions, limit)
    end

    assert {:ok, _} = Valimc.TestWorld.owner(ctx.other)
  end

  # What a saved entity that crashes every tick does to its section.
  test "a section that keeps crashing soon after it loads is refused", ctx do
    section = Valimc.TestWorld.section(ctx.key)
    failures = fn -> :sys.get_state(Directory).failures[section] end

    end_owner = fn reason ->
      Valimc.TestWait.until(fn -> match?({:ok, _}, Valimc.TestWorld.owner(ctx.key)) end)
      {:ok, {pid, _}} = Valimc.TestWorld.owner(ctx.key)
      monitor = Process.monitor(pid)
      GenServer.stop(pid, reason)
      assert_receive {:DOWN, ^monitor, _, _, _}, 30_000
      Valimc.TestWait.until(fn -> Valimc.TestWorld.lookup(ctx.key) == nil end)
      await_name_release(ctx.key)
    end

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        end_owner.(:crash)
        assert %{count: 1} = failures.()
        end_owner.(:normal)
        assert failures.() == nil

        for _ <- 1..5, do: end_owner.(:crash)
      end)

    assert log =~ "crashed soon after loading, failure 5 in a row"
    assert Valimc.TestWorld.region(ctx.key) == {:error, {:reject, {:region_load, :poisoned}}}
  end

  defp await_name_release(key, _budget \\ nil) do
    Valimc.TestWait.until(fn -> Valimc.TestWorld.registered(key) == [] end)
    :ok
  end
end
