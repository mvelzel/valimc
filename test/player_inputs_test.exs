defmodule Valimc.PlayerInputsTest do
  @moduledoc "A player's packets reach its group once each and in order, with one message at a time (VMC-100)."
  use ExUnit.Case, async: true
  alias Valimc.Player.Inputs

  test "packets sent while a message waits come along with it, in order" do
    ref = Inputs.new()
    assert Inputs.add(ref, 1, [:a]) == {:send, [:a]}
    assert Inputs.add(ref, 3, [:b, :c]) == :held
    assert Inputs.add(ref, 4, [:d]) == :held
    assert Inputs.take(ref, [:a]) == [:a, :b, :c, :d]

    assert Inputs.add(ref, 5, [:e]) == {:send, [:e]}
    assert Inputs.take(ref, [:e]) == [:e]
  end

  test "a session that ended leaves nothing behind" do
    ref = Inputs.new()
    {:send, _} = Inputs.add(ref, 1, [:a])
    :held = Inputs.add(ref, 2, [:b])
    Inputs.forget(ref)
    assert Inputs.take(ref, []) == []
  end

  test "none is lost or overtaken while both sides run" do
    last = 3_000

    # Many at once, so that either side is often interrupted between two steps.
    run = fn _ ->
      ref = Inputs.new()
      group = self()

      spawn_link(fn ->
        for n <- 1..last do
          with {:send, packets} <- Inputs.add(ref, n, [n]), do: send(group, {:inputs, packets})
        end
      end)

      gather(ref, last, []) == Enum.to_list(1..last)
    end

    rounds = Task.async_stream(1..100, run, max_concurrency: 40, timeout: 60_000)
    assert Enum.count(rounds, &(&1 != {:ok, true})) == 0
  end

  defp gather(ref, last, got) do
    receive do
      {:inputs, packets} ->
        {:message_queue_len, waiting} = Process.info(self(), :message_queue_len)
        assert waiting <= 1
        got = Enum.reverse(Inputs.take(ref, packets), got)
        if hd(got ++ [0]) == last, do: Enum.reverse(got), else: gather(ref, last, got)
    after
      5_000 -> Enum.reverse(got)
    end
  end
end
