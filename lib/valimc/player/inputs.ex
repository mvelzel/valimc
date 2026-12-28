defmodule Valimc.Player.Inputs do
  @moduledoc """
  A player's packets on their way from the connection to the group that hosts
  its session (VMC-100). At most one message with packets of a player waits in
  the group's mailbox: what the client sends meanwhile gathers here, and the
  group takes it along when it comes to that message. A group that is behind
  so has one message per player before a chunk or another player's message, not
  one for every packet since, and runs a player's packets together.

  `Valimc.Net.Link` bounds what one client may have waiting.
  """

  # No message with packets waits at the group; one does; one does, and
  # packets are held here for it. Only the connection adds and only the group
  # takes, so an exchange of the state decides who acts on what was added. The
  # connection sends again only once the group has gone idle, which it does
  # with nothing held: a later message would else overtake what it still takes.
  @idle 0
  @waiting 1
  @held 2

  def init! do
    :ets.new(__MODULE__, [:named_table, :public, :duplicate_bag, write_concurrency: true])
  end

  @doc "A connection's packets, none yet."
  def new, do: :atomics.new(1, signed: false)

  @doc """
  `packets`, the connection's `number`th and those before: `{:send, packets}`
  to the group in a message now, or `:held` for the message that waits there.
  """
  def add(ref, number, packets) do
    if :atomics.compare_exchange(ref, 1, @idle, @waiting) == :ok do
      {:send, packets}
    else
      :ets.insert(__MODULE__, {ref, number, packets})
      # The group may have come to its message, and taken, since.
      if :atomics.exchange(ref, 1, @held) == @idle, do: {:send, []}, else: :held
    end
  end

  @doc "The group came to a message with `packets`: those, and what was held since, in order."
  def take(ref, packets) do
    case :atomics.compare_exchange(ref, 1, @waiting, @idle) do
      @held ->
        :atomics.put(ref, 1, @waiting)
        take(ref, packets ++ held(ref))

      _ ->
        packets
    end
  end

  @doc "The session ended: nobody takes what it did not."
  def forget(ref), do: :ets.delete(__MODULE__, ref)

  defp held(ref) do
    for {_, _, packets} <- __MODULE__ |> :ets.take(ref) |> List.keysort(1),
        packet <- packets,
        do: packet
  end
end
