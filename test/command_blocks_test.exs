defmodule Valimc.CommandBlocksTest do
  @moduledoc """
  Command blocks in their owners (VMC-053r2): who opens and edits one, what an
  edit begins, what is stored, and that they cost a group no command. What
  they run and when is compared with vanilla's server
  (`scripts/command_scripts/command_blocks.txt`).
  """
  use ExUnit.Case, async: true
  alias Valimc.Blocks.CommandBlock
  alias Valimc.Data.{Blocks, NBT}
  alias Valimc.Protocol.SetCommandBlock
  alias Valimc.{TestRegion, TestScope, TestWorld}
  alias Valimc.World.{BlockEntities, CommandRuns, Region}

  @impulse Blocks.state("command_block", %{"facing" => "east", "conditional" => "false"})
  @repeating Blocks.state("repeating_command_block", %{
               "facing" => "east",
               "conditional" => "false"
             })

  setup do
    nonce = System.unique_integer([:positive])
    a = {52_000 + rem(nonce, 3_333) * 3, 3530}
    base = Path.join(System.tmp_dir!(), "valimc-command-#{nonce}")

    TestScope.isolate([a],
      world_path: base,
      region_ticks: :manual,
      region_commit_ms: 600_000,
      regionizer: false
    )

    on_exit(fn ->
      for {pid, _} <- TestWorld.registered(a), do: TestScope.kill(pid)
      File.rm_rf(base)
    end)

    {:ok, owner} = TestWorld.item_owner(a)
    TestScope.simulate(owner, a)
    {rx, rz} = a
    at = {rx * 128 + 20, 64, rz * 128 + 20}
    {:ok, observed} = Region.observe_blocks(owner, [at])
    {:ok, _} = Region.set_blocks(owner, observed.fence, %{at => @impulse})
    %{a: a, owner: owner, at: at}
  end

  defp use(owner, {x, y, z} = at, operator) do
    Region.menu(owner, self(), at, %{
      kind: :open,
      mode: :creative,
      operator: operator,
      player: <<1::128>>,
      eye: {x + 0.5, y + 1.6, z + 2.5},
      feet: {x + 0.5, y * 1.0, z + 2.5},
      expires: TestRegion.grant_expires(),
      hand: :main,
      secondary: false,
      main: false,
      off: false,
      held: nil,
      face: 3,
      cursor: {0.5, 0.5, 0.5}
    })
  end

  defp update(fields) do
    Map.merge(
      %{command: "", mode: :redstone, track: true, conditional: false, auto: false},
      Map.new(fields)
    )
  end

  defp stored(owner, at) do
    section = TestRegion.section(owner)
    block = Valimc.TestBlocks.get(at)
    {block, section.block_entities |> BlockEntities.tag(at, block) |> CommandBlock.read(block)}
  end

  test "only who may use operator blocks opens one", %{owner: owner, at: at} do
    refute match?({:command_block, _}, use(owner, at, false))
    assert {:command_block, packet} = use(owner, at, true)
    assert packet |> elem(1) |> IO.iodata_to_binary() =~ "UpdateLastExecution"
  end

  test "an edit turns the block, keeps its data and begins an active one", ctx do
    %{owner: owner, at: at} = ctx
    assert {:ok, true} = Region.edit_command_block(owner, at, update(command: "say a"))
    assert {@impulse, %{command: "say a", auto: false}} = stored(owner, at)
    {:ok, _} = Region.step(owner, 2)
    assert {_, %{output: nil, last: nil}} = stored(owner, at)

    edit = update(command: "scoreboard players get nobody none", mode: :auto, auto: true)
    assert {:ok, true} = Region.edit_command_block(owner, at, edit)
    assert {@repeating, %{auto: true, met: true, successes: 0}} = stored(owner, at)

    {:ok, _} = Region.step(owner, 1)
    Valimc.TestWait.until(fn -> elem(stored(owner, at), 1).output != nil end)

    # What does not change is not written again: only when it last ran moves on.
    entries = TestRegion.section(owner).block_entities.entries

    :ok = Region.flush(elem(owner, 0))
    TestScope.kill(elem(owner, 0))
    {:ok, owner} = TestWorld.item_owner(ctx.a)
    assert {@repeating, %{auto: true, output: output}} = stored(owner, at)
    assert output != nil and map_size(entries) == 1

    # Without its output kept, it forgets what it said.
    assert {:ok, true} = Region.edit_command_block(owner, at, %{edit | track: false})
    assert {_, %{track: false, output: nil}} = stored(owner, at)
    {x, y, z} = at
    assert {:ok, nil} = Region.edit_command_block(owner, {x, y + 1, z}, edit)
  end

  test "a saved compound reads as it was written" do
    record = %CommandBlock{
      command: "say hi",
      successes: 3,
      name: {:string, "Bob"},
      track: true,
      output: {:string, "said"},
      last: 12,
      powered: true,
      met: true,
      auto: true
    }

    assert CommandBlock.read(CommandBlock.write(record, {1, 2, 3}), @impulse) == record

    {:compound, fields} = CommandBlock.shown(%{record | track: false, update: false}, {1, 2, 3})

    assert fields |> Map.keys() |> Enum.sort() ==
             ~w(Command CustomName SuccessCount TrackOutput UpdateLastExecution auto conditionMet
                powered)

    # Fields that are missing, and a block no one wrote in.
    {:compound, bare} =
      CommandBlock.write(CommandBlock.read({:compound, %{}}, @impulse), {0, 0, 0})

    assert bare["TrackOutput"] == {:byte, 1} and bare["UpdateLastExecution"] == {:byte, 1}
    chain = Blocks.default_state("chain_command_block")

    assert CommandBlock.read(nil, chain).auto and
             not CommandBlock.read({:compound, %{}}, chain).auto

    assert is_binary(IO.iodata_to_binary(NBT.write({:compound, bare})))
  end

  test "a command runs at most once in a tick, and not at all where they do not work" do
    record = %CommandBlock{command: "say hi", successes: 2}
    assert {:run, ^record} = CommandBlock.start(record, 5, true)
    assert {:done, %{successes: 0, last: 5}} = CommandBlock.start(record, 5, false)
    ran = CommandBlock.ran(record, 5, 1, {:string, "ok"})
    assert %{successes: 1, last: 5, output: {:string, "ok"}} = ran
    assert :again = CommandBlock.start(ran, 5, true)
    assert {:run, _} = CommandBlock.start(ran, 6, true)
    assert {:run, _} = CommandBlock.start(%{ran | update: false}, 5, true)

    assert {:done, %{successes: 1, output: {:string, "#itzlipofutzli"}, last: nil}} =
             CommandBlock.start(%{record | command: "SEARGE"}, 5, false)
  end

  test "a group's runner takes one run at a time, and skips a repeating block still at it" do
    test = self()

    # The test's process is the group.
    run = fn key, repeat ->
      job = %{
        command: "return 3",
        time: 1,
        track: true,
        name: {:string, "@"},
        dimension: :overworld,
        position: {0.5, 0.0, 0.5},
        rotation: {0.0, 0.0},
        then: fn {successes, _output} ->
          send(test, {key, self(), successes})
          receive do: (:go -> :done)
        end
      }

      CommandRuns.run(%{key: key, repeat: repeat, next: {:run, job}})
    end

    run.(:clock, true)
    run.(:clock, true)
    run.(:impulse, false)
    run.(:impulse, false)
    assert_receive {:clock, clock, 1}, 5_000
    refute_receive {_, _, _}, 50
    send(clock, :go)
    # One that dies takes only its own run with it.
    assert_receive {:impulse, first, 1}, 5_000

    ExUnit.CaptureLog.capture_log(fn ->
      Process.exit(first, :kill)
      assert_receive {:impulse, second, 1}, 5_000
      assert second != first
      send(second, :go)
    end)

    run.(:clock, true)
    assert_receive {:clock, clock, 1}, 5_000
    send(clock, :go)
    refute_receive {_, _, _}, 50
  end

  test "the screen's packet" do
    head = <<-3::signed-26, 7::signed-26, 100::signed-12, 3, "say">>

    assert {:ok,
            %{
              position: {-3, 100, 7},
              command: "say",
              mode: :auto,
              track: true,
              conditional: false,
              auto: true
            }} = SetCommandBlock.decode(head <> <<1, 5>>)

    assert {:ok, %{mode: :redstone, conditional: true}} = SetCommandBlock.decode(head <> <<2, 2>>)
    assert {:error, _} = SetCommandBlock.decode(head <> <<3, 0>>)
    assert {:error, _} = SetCommandBlock.decode(head <> <<1>>)
    assert {:error, _} = SetCommandBlock.decode(head <> <<1, 1, 1>>)
    assert {:error, _} = SetCommandBlock.decode(<<1, 2>>)
  end
end
