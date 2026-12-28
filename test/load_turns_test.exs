defmodule Valimc.World.LoadTurnsTest do
  use ExUnit.Case, async: true
  alias Valimc.World.LoadTurns

  test "no more load at once than there are turns, first come first served" do
    server = start_supervised!({LoadTurns, name: :turns_test, turns: 2})
    test = self()

    pids =
      for n <- 1..4 do
        pid =
          spawn(fn ->
            LoadTurns.take(server, fn ->
              send(test, {:in, n})
              receive do: (:done -> :ok)
            end)

            send(test, {:out, n})
          end)

        # Each asks before the next.
        Valimc.TestWait.until(fn -> Process.info(pid, :status) == {:status, :waiting} end)
        pid
      end

    assert_receive {:in, 1}
    assert_receive {:in, 2}
    refute_receive {:in, _}, 20

    # One that is done lets the next in, and so does one that dies.
    send(hd(pids), :done)
    assert_receive {:out, 1}
    assert_receive {:in, 3}
    refute_receive {:in, _}, 20
    Process.exit(Enum.at(pids, 1), :kill)
    assert_receive {:in, 4}
  end

  test "a load that fails gives its turn back" do
    server = start_supervised!({LoadTurns, name: :turns_fail_test, turns: 1})
    assert catch_exit(LoadTurns.take(server, fn -> exit(:broken) end)) == :broken
    assert LoadTurns.take(server, fn -> :loaded end) == :loaded
  end
end
