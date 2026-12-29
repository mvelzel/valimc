defmodule Valimc.WorldTest do
  use ExUnit.Case, async: false
  alias Valimc.World
  alias Valimc.World.Region
  alias Valimc.Protocol.Wire

  test "negative chunk/region boundaries use floor division" do
    assert Valimc.Data.Grid.chunk_key(-0.5, -16.1) == {-1, -2}
    assert Valimc.Data.Grid.region_key({-1, -9}) == {-1, -2}
  end

  test "a saturated encoder pool does not block region state operations" do
    blockers =
      for n <- 1..System.schedulers_online() do
        work = fn ->
          receive do
            :release -> :ok
          end
        end

        {:ok, _, job} =
          Valimc.World.Jobs.start(%Valimc.World.Jobs{}, n, work, slots: :chunk_encode)

        job.pid
      end

    try do
      task = Task.async(fn -> Valimc.TestWorld.chunk({880, 880}) end)
      assert Task.yield(task, 20) == nil
      assert :ok = Valimc.TestBlocks.set({14081, 64, 14081}, 1)
      assert Valimc.TestBlocks.get({14081, 64, 14081}) == 1
      for pid <- blockers, do: send(pid, :release)
      assert is_binary(Task.await(task, 60_000))
    after
      for pid <- blockers, do: send(pid, :release)
    end
  end

  test "racing creation requests converge on one region owner" do
    # Far from every other test's sections: with one next to it loaded, the
    # regionizer may merge the two groups, and move this one, between requests.
    pids =
      1..64
      |> Task.async_stream(
        fn _ ->
          {:ok, pid} = Valimc.TestWorld.region({-4100, -4100})
          pid
        end,
        timeout: 60_000,
        max_concurrency: 64
      )
      |> Enum.map(fn {:ok, pid} -> pid end)

    assert length(Enum.uniq(pids)) == 1
  end

  test "concurrent encodes share a binary and mutations invalidate the cache" do
    key = {800, 800}
    before_count = Valimc.Data.Metrics.snapshot()[:chunks_encoded] || 0

    frames =
      1..64
      |> Task.async_stream(fn _ -> Valimc.TestWorld.chunk(key) end,
        timeout: 60_000,
        max_concurrency: 64
      )
      |> Enum.map(fn {:ok, frame} -> frame end)

    assert length(Enum.uniq(frames)) == 1
    assert (Valimc.Data.Metrics.snapshot()[:chunks_encoded] || 0) - before_count == 1
    assert :ok = Valimc.TestBlocks.set({12801, 64, 12801}, 1)
    changed = Valimc.TestWorld.chunk(key)
    refute changed == hd(frames)
    chunk = Valimc.Protocol.Data.id(:play, :clientbound, "level_chunk_with_light")
    assert {:ok, ^chunk, _, <<>>} = Wire.next_frame(changed, 2_097_152, 256)
    assert Valimc.TestBlocks.get({12801, 64, 12801}) == 1
  end

  test "a chunk's packet is published for connections and withdrawn with a change" do
    key = {808, 808}
    frame = Valimc.TestWorld.chunk(key)
    assert [{^key, {:frame, ^frame}}] = Valimc.TestWorld.sendable([key], 1)
    assert :ok = Valimc.TestBlocks.set({808 * 16 + 1, 64, 808 * 16 + 1}, 1)
    # The change withdrew it: the connection asks without waiting for the reply.
    assert [{^key, {:owner, pid}}] = Valimc.TestWorld.sendable([key], 1)
    request = World.request_chunk(pid, key)
    assert {:reply, changed} = :gen_server.receive_response(request, 60_000)
    refute changed == frame
    assert [{^key, {:frame, ^changed}}] = Valimc.TestWorld.sendable([key], 1)
  end

  # Sections more than three apart are never in one group (VMC-077j2).
  test "separate groups continue responding when one is suspended" do
    {:ok, _} = Valimc.TestWorld.owner({101, 101})
    # A group merged away retires (VMC-077y): suspend the one that holds it.
    :ok = Valimc.World.Regionizer.settle(:overworld)
    {:ok, a} = Valimc.TestWorld.region({101, 101})
    {:ok, b} = Valimc.TestWorld.owner({106, 106})
    :sys.suspend(a)
    position = {106 * 128, 63, 106 * 128}

    try do
      assert {:ok, %{blocks: %{^position => 9}}} = Region.observe_blocks(b, [position])
    after
      :sys.resume(a)
    end
  end

  test "region files preserve flushed edits across process replacement" do
    path = Path.join(System.tmp_dir!(), "valimc-test-#{System.unique_integer([:positive])}")
    old = Valimc.config(:world_path)
    Application.put_env(:valimc, :world_path, path)

    try do
      {:ok, pid} = Valimc.TestWorld.region({103, 103})
      pos = {13184, 65, 13184}
      assert :ok = Valimc.TestBlocks.set(pos, 1)
      assert :ok = World.Region.flush(pid)
      ref = Process.monitor(pid)
      assert :ok = DynamicSupervisor.terminate_child(Valimc.RegionSupervisor, pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}
      {:ok, replacement} = Valimc.TestWorld.region({103, 103})
      assert replacement != pid
      assert Valimc.TestBlocks.get(pos) == 1
      DynamicSupervisor.terminate_child(Valimc.RegionSupervisor, replacement)
    after
      Application.put_env(:valimc, :world_path, old)
      File.rm_rf!(path)
    end
  end
end
