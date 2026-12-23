defmodule Valimc.ScoreboardTest do
  @moduledoc """
  The scoreboard's owner (VMC-052b): what the vanilla stage cannot see. Its
  board survives a restart and a crash, each broadcast carries the version a
  joining connection compares, play's batches stay one at a time, and an
  export and an import carry the file.
  """
  use ExUnit.Case, async: false
  alias Valimc.Text
  alias Valimc.World.Scoreboard
  alias Valimc.World.Scoreboard.{Board, Feed, Names, Saved}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    name = :"scoreboard_#{System.unique_integer([:positive])}"
    test = self()
    on_exit(fn -> if :ets.whereis(name) != :undefined, do: :ets.delete(name) end)
    options = [dir: dir, name: name, broadcast: &send(test, &1)]
    {:ok, owner} = Scoreboard.start_link(options)
    %{owner: owner, options: options, name: name}
  end

  defp fill(owner) do
    alice = Names.name_holder("Alice")
    {:ok, _} = Scoreboard.run(owner, :add_objective, ["kills", "dummy", Text.literal("K")])
    Scoreboard.run(owner, :set_scores, [[alice], "kills", 7])
    {:ok, _} = Scoreboard.run(owner, :add_team, ["red", Text.literal("red")])
    {:ok, _} = Scoreboard.run(owner, :join_team, ["red", ["Alice"]])
  end

  test "a stopped owner's board is in the world's file", %{owner: owner, options: options} do
    fill(owner)
    {_, board} = Scoreboard.join(owner)
    GenServer.stop(owner)
    {:ok, saved} = Saved.read(Saved.path(options[:dir]))
    assert saved == board

    :ets.delete(options[:name])
    {:ok, owner} = Scoreboard.start_link(options)
    {_, loaded} = Scoreboard.join(owner)
    assert loaded == board
  end

  test "a crashed owner goes on from what it published", %{owner: owner, options: options} do
    Process.flag(:trap_exit, true)
    fill(owner)
    {version, board} = Scoreboard.join(owner)
    Process.exit(owner, :kill)
    assert_receive {:EXIT, ^owner, :killed}

    {:ok, owner} = Scoreboard.start_link(options)
    assert {^version, ^board} = Scoreboard.join(owner)
  end

  test "a broadcast carries the version a joining connection holds back by", %{owner: owner} do
    {:ok, _} = Scoreboard.run(owner, :add_team, ["red", Text.literal("red")])
    assert_receive {:scoreboard, version, [_ | _]}
    assert {^version, board} = Scoreboard.join(owner)
    assert length(Board.join_packets(board)) == 1

    # Nothing changed: no broadcast, the same version.
    Scoreboard.run(owner, :leave_teams, [["Alice"]])
    refute_receive {:scoreboard, _, _}, 20
    assert {^version, _} = Scoreboard.join(owner)
  end

  test "an export writes vanilla's file and an import reads it", ctx do
    fill(ctx.owner)
    {_, board} = Scoreboard.join(ctx.owner)

    [created, vanilla, imported] =
      for name <- ~w(created vanilla imported), do: Path.join(ctx.tmp_dir, name)

    :ok = Valimc.Worldgen.Generator.create(created, 99, features: false)
    :ok = Saved.write(Saved.path(created), board)
    {:ok, _} = Valimc.Storage.Anvil.Export.run(created, vanilla)
    {:ok, written} = Saved.read(Path.join(vanilla, "data/minecraft/scoreboard.dat"))
    assert written == board

    File.mkdir_p!(Path.join(vanilla, "dimensions/minecraft/overworld/region"))
    {:ok, _} = Valimc.Storage.Anvil.Import.run(vanilla, imported)
    {:ok, read} = Saved.read(Saved.path(imported))
    assert read == board
    refute File.exists?(Path.join(imported, "vanilla/data/minecraft/scoreboard.dat"))
  end

  # On the server's own board, which `Feed` casts to.
  test "a process has one batch at the owner, however much happens meanwhile" do
    name = "feed#{System.unique_integer([:positive])}"
    holder = Names.name_holder(name)
    {:ok, _} = Scoreboard.run(:add_objective, [name, "teamkill.red", Text.literal(name)])
    on_exit(fn -> Scoreboard.run(:remove_objective, [name]) end)

    owner = Process.whereis(Scoreboard)
    :sys.suspend(owner)

    # A hundred deaths a tick, for ten ticks the owner does not answer.
    for _ <- 1..10 do
      for _ <- 1..100, do: Feed.add("teamkill.red", holder)
      Feed.flush()
    end

    {:message_queue_len, queued} = Process.info(owner, :message_queue_len)
    assert queued <= 1
    :sys.resume(owner)
    :sys.get_state(owner)
    Feed.flush()
    :sys.get_state(owner)
    assert Scoreboard.score(name, name).value == 1_000
  end
end
