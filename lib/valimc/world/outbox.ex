defmodule Valimc.World.Outbox do
  @moduledoc """
  What a group sends to connections, gathered (VMC-057b). A step, a swing and
  a changed block go to everyone near; sent one by one, two hundred players
  among each other took a fifth of their group's time. A group notes what it
  sends, once for each place or connection it goes to, and `settle/0` sends
  each connection all of it in one message, in the order it was noted:
  `{:deliveries, lists}`, each list sorted by number. What goes to a crowd is
  one binary they share (VMC-100), as a message is copied for each it is sent
  to: each of three hundred players' connections takes the three hundred
  swings of a second out itself. A block's
  acknowledgement therefore never comes before its change. A call is answered
  after what it made the group send (`flush/0`).

  Any other process has nothing gathered and sends at once, as does anything
  sent to a process that did not say it reads such messages (`reader/0`).
  """
  alias Valimc.Data.Grid
  alias Valimc.Player.{ChunkView, PlayerList}

  @key {__MODULE__, :noted}
  @readers Valimc.World.OutboxReaders
  # From so many readers on a list is sent as one binary.
  @crowd 8
  # With messages waiting, what is noted waits this long for more.
  @wait_us 5_000

  @doc "The table of those that read `{:deliveries, lists}` (`Valimc.Player.PlayerList` keeps it)."
  def readers, do: @readers

  @doc "This process reads `{:deliveries, lists}`."
  def reader, do: :ets.insert(@readers, {self()})

  @doc "This process gathers what it sends, and calls `settle/0` after each callback."
  def open, do: Process.put(@key, {0, %{}, now()})

  @doc "Whether this process gathers."
  def open?, do: Process.get(@key) != nil

  @doc "`event` to the subscribers of the section `key` (`Valimc.World.publish/2`)."
  # Whoever drops an item or orb that was picked up from its view expects to
  # have been told (`Valimc.Net.Link`): that goes at once.
  def publish(key, event) do
    if open?() and not pickup?(event),
      do: note(key, {:event, event}),
      else: Enum.each(audience(key), &tell(&1, {:event, event}))
  end

  @doc "`event` to the players that may see `player` (`PlayerList.around/1`)."
  def around(player, event) do
    to =
      {:around, Map.get(player, :dimension, :overworld),
       {Grid.chunk_key(player.x, player.z), ChunkView.server_distance()}}

    if open?(),
      do: note(to, {:event, event}),
      else: Enum.each(audience(to), &tell(&1, {:event, event}))
  end

  @doc "`message` to the process `pid`."
  def to(pid, message) do
    if open?(), do: note(pid, message), else: tell(pid, message)
    :ok
  end

  @doc "Send what is noted, unless more messages wait and it has not waited long."
  def settle do
    case Process.get(@key) do
      {_, noted, since} when noted != %{} ->
        if now() - since >= @wait_us or
             Process.info(self(), :message_queue_len) == {:message_queue_len, 0},
           do: flush(),
           else: :ok

      _ ->
        :ok
    end
  end

  @doc "Send all that is noted."
  def flush do
    case Process.get(@key) do
      {_, noted, _} when noted != %{} ->
        PlayerList.settle()
        send_all(noted)
        Process.put(@key, {0, %{}, now()})
        :ok

      _ ->
        :ok
    end
  end

  @doc "The messages of `lists` in order."
  def messages([list]), do: opened(list)
  def messages(lists), do: lists |> Enum.map(&opened/1) |> :lists.merge()

  defp opened(list) when is_binary(list), do: :erlang.binary_to_term(list)
  defp opened(list), do: list

  defp note(to, message) do
    {number, noted, since} = Process.get(@key)

    noted =
      case noted do
        %{^to => list} -> %{noted | to => [{number, message} | list]}
        _ -> Map.put(noted, to, [{number, message}])
      end

    Process.put(@key, {number + 1, noted, since})
    :ok
  end

  # Places that share their audience share one list.
  defp send_all(noted) do
    noted
    |> Enum.group_by(fn {to, _} -> shared(to) end, fn {_, list} -> Enum.reverse(list) end)
    |> Enum.reduce(%{}, fn {to, lists}, mail ->
      audience = audience(to)
      list = lists |> messages() |> shared_by(Enum.count(audience))

      Enum.reduce(audience, mail, fn pid, mail ->
        case mail do
          %{^pid => more} -> %{mail | pid => [list | more]}
          _ -> Map.put(mail, pid, [list])
        end
      end)
    end)
    |> Enum.each(fn {pid, lists} -> mail(pid, lists) end)
  end

  # One message alone goes as it is (`mail/2`).
  defp shared_by([_, _ | _] = list, readers) when readers >= @crowd,
    do: :erlang.term_to_binary(list)

  defp shared_by(list, _readers), do: list

  defp shared({:around, dimension, view}), do: {:sections, ChunkView.regions(view, dimension)}
  defp shared(to), do: to

  defp audience(pid) when is_pid(pid), do: [pid]
  defp audience({:around, _, _} = to), do: audience(shared(to))
  defp audience({:sections, keys}), do: PlayerList.nearby(keys)

  defp audience({_, _, _} = key),
    do: for({pid, _} <- Registry.lookup(Valimc.VisibilityRegistry, key), do: pid)

  defp mail(pid, [[{_, message}]]), do: tell(pid, message)

  defp mail(pid, lists) do
    if :ets.member(@readers, pid),
      do: send(pid, {:deliveries, lists}),
      else: for({_, message} <- messages(lists), do: tell(pid, message))
  end

  # A player's own doings, which its session sends it itself.
  defp tell(pid, {:event, {:player_packet, pid, _, _, _}}), do: :ok

  defp tell(pid, message) do
    PlayerList.settle()
    send(pid, message)
  end

  defp pickup?({:in_dimension, _, event}), do: pickup?(event)

  defp pickup?(event),
    do: is_tuple(event) and elem(event, 0) in [:item_pickup, :experience_pickup]

  defp now, do: System.monotonic_time(:microsecond)
end
