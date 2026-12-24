defmodule Valimc.TraderTimerTest do
  # VMC-097d: the server's one timer of its wandering traders.
  use ExUnit.Case, async: true
  alias Valimc.World.TraderTimer

  @moduletag :tmp_dir

  test "a day passes between tries, and each that brings none is likelier than the last" do
    # Twenty times 1200 ticks: only the last may try.
    {tries, timer} = Enum.map_reduce(1..20, TraderTimer.new(), &TraderTimer.count(&2, &1))
    assert Enum.count(tries, & &1) == 1 and List.last(tries)
    assert timer == %{spawn_delay: 24_000, spawn_chance: 50}

    up = fn chance -> %{spawn_delay: 1200, spawn_chance: chance} end
    # `nextInt(100) <= chance`.
    assert {true, %{spawn_chance: 75}} = TraderTimer.count(up.(50), 50)
    assert {false, %{spawn_chance: 75}} = TraderTimer.count(up.(75), 76)
  end

  test "the groups' players are drawn from together, once for each 1200 ticks", %{tmp_dir: dir} do
    timer = %{spawn_delay: 1200, spawn_chance: 100}
    assert TraderTimer.write(dir, timer) == :ok and TraderTimer.read(dir) == timer
    assert TraderTimer.read(Path.join(dir, "none")) == TraderTimer.new()

    told = fn state, period, player ->
      {:noreply, state} = TraderTimer.handle_cast({:due, period, self(), [player]}, state)
      state
    end

    state = %{timer: timer, period: nil, players: nil}
    first = told.(state, 7, {0.0, 64.0, 0.0})
    assert first.timer == timer
    assert told.(first, 7, {0.0, 64.0, 0.0}) == first
    due = first |> told.(8, {1.0, 64.0, 0.0}) |> told.(8, {900.0, 64.0, 0.0})
    assert due.timer.spawn_delay == 24_000 and length(due.players) == 2

    # One draw in ten goes to a group, for either player.
    for _ <- 1..300, do: TraderTimer.handle_info(:draw, due)
    sent = Stream.repeatedly(&trader_try/0) |> Enum.take_while(& &1)
    assert length(sent) in 8..70
    assert Enum.sort(Enum.uniq(sent)) == [{1.0, 64.0, 0.0}, {900.0, 64.0, 0.0}]
  end

  defp trader_try do
    receive do
      {:trader_try, at} -> at
    after
      0 -> nil
    end
  end
end
