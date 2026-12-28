defmodule Valimc.World.OutboxTest do
  use ExUnit.Case, async: true

  alias Valimc.World.Outbox

  @at %{dimension: :overworld, x: 900_000.0, z: 900_000.0}

  # `count` connections in the section of `@at`; the first two pass on what
  # they get.
  defp connections(count) do
    test = self()
    section = Valimc.Data.Grid.section(:overworld, Valimc.Data.Grid.chunk_key(@at.x, @at.z))

    for n <- 1..count do
      pid =
        spawn_link(fn ->
          {:ok, _} = Registry.register(Valimc.VisibilityRegistry, section, nil)
          if n <= 2, do: listen(test), else: Process.sleep(:infinity)
        end)

      :ets.insert(Outbox.readers(), {pid})
      :ets.insert(Valimc.SpatialIndex, {{section, pid}})

      on_exit(fn ->
        :ets.delete(Outbox.readers(), pid)
        :ets.delete(Valimc.SpatialIndex, {section, pid})
      end)

      pid
    end
  end

  defp listen(test) do
    receive do
      {:deliveries, lists} ->
        send(test, {:got, self(), for({_, message} <- Outbox.messages(lists), do: message)})

      message ->
        send(test, {:got, self(), [message]})
    end

    listen(test)
  end

  defp swing(n), do: {:player_packet, nil, n, {1, <<>>}, {256, <<>>}}
  defp view(x), do: {:player_out, [{:view, %{x: x, teleport_pending: false}}]}

  test "what a player does goes out at once to a few" do
    [pid, other | _] = connections(5)
    Outbox.open()

    for n <- 1..3 do
      Outbox.around(@at, swing(n))
      Outbox.settle()
      message = {:event, swing(n)}
      assert_receive {:got, ^pid, [^message]}
      assert_receive {:got, ^other, [^message]}
    end
  end

  test "in a throng it waits for the tick, and a player's own answers do not" do
    [pid, other | _] = connections(60)
    Outbox.open()
    Outbox.around(@at, swing(1))
    Outbox.flush()
    assert_receive {:got, ^pid, [{:event, {:player_packet, nil, 1, _, _}}]}
    assert_receive {:got, ^other, [_]}

    section = Valimc.Data.Grid.section(:overworld, Valimc.Data.Grid.chunk_key(@at.x, @at.z))
    step = {:sound, {900_000.0, 64.0, 900_000.0}, 16.0, {1, <<>>}, nil}
    Outbox.around(@at, swing(2))
    Outbox.publish(section, step)
    Outbox.to(pid, view(1.0))
    Outbox.to(other, view(2.0))
    Outbox.settle()
    refute_receive {:got, ^pid, _}, 10

    # Its answer comes after what its connection was told before.
    Outbox.to(pid, :answer)
    Outbox.settle()
    first = view(1.0)
    assert_receive {:got, ^pid, [^first, :answer]}
    refute_received {:got, ^other, _}

    Outbox.flush()
    swing = {:event, swing(2)}
    second = view(2.0)
    step = {:event, step}
    assert_receive {:got, ^pid, [^swing, ^step]}
    assert_receive {:got, ^other, [^swing, ^step, ^second]}

    # Without a tick it goes by itself.
    Outbox.around(@at, swing(3))
    Process.sleep(60)
    Outbox.settle()
    assert_receive {:got, ^pid, [{:event, {:player_packet, nil, 3, _, _}}]}
  end
end
