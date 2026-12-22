defmodule Valimc.CrashBlocksTest do
  @moduledoc """
  Blocks changed since a section's last checkpoint survive a crash and the
  checkpoint after it (VMC-091): the log gives them back as cells, which the
  next checkpoint has to fold into their columns.
  """
  use ExUnit.Case, async: false
  alias Valimc.{TestBlocks, TestScope, TestWait, TestWorld}
  alias Valimc.World.{Region, RegionStorage}

  test "blocks replayed from the log after a crash are in the next checkpoint" do
    nonce = System.unique_integer([:positive])
    {rx, rz} = key = {73_000 + rem(nonce, 111) * 9, 2911}
    base = Path.join(System.tmp_dir!(), "valimc-crash-blocks-#{nonce}")
    File.mkdir_p!(base)
    TestScope.isolate(TestScope.neighborhood(key), world_path: base, region_ticks: :manual)

    on_exit(fn ->
      for {pid, _} <- TestWorld.registered(key), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    at = {rx * 128 + 20, 70, rz * 128 + 20}
    stone = Valimc.Data.Blocks.default_state("stone")
    {:ok, {pid, _}} = TestWorld.owner(key)
    TestBlocks.set(at, stone)

    # In the log, in no checkpoint: a flush would write one.
    TestWait.until(fn ->
      {:ok, _, records} = RegionStorage.records(base, :overworld, key)
      records[{:cell, at}] == stone
    end)

    TestScope.kill(pid)
    {:ok, {pid, _}} = TestWorld.owner(key)
    assert TestBlocks.get(at) == stone

    :ok = Region.flush(pid)
    TestScope.kill(pid)
    {:ok, _} = TestWorld.owner(key)
    assert TestBlocks.get(at) == stone
  end
end
