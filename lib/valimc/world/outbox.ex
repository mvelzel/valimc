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

  In a throng a player's own answers go out as fast, but not what it does for
  others to see or hear, nor where it now stands: those wait for the group's
  next tick, as its movement does. Sent as they came, they were a write to each
  of four hundred connections, fifty a second to each where 27 do.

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
  # So many around one player are a throng, whose sights wait at most a tick.
  @throng 50
  @tick_us 50_000

  @doc "The table of those that read `{:deliveries, lists}` (`Valimc.Player.PlayerList` keeps it)."
  def readers, do: @readers

  @doc "This process reads `{:deliveries, lists}`."
  def reader, do: :ets.insert(@readers, {self()})

  @doc "This process gathers what it sends, and calls `settle/0` after each callback."
  def open, do: Process.put(@key, fresh(false))

  defp fresh(throng) do
    now = now()
    %{number: 0, noted: %{}, held: %{}, sent: now, flushed: now, throng: throng}
  end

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
      %{noted: noted, held: held} when noted == %{} and held == %{} ->
        :ok

      %{noted: noted} = box ->
        now = now()

        cond do
          now - box.flushed >= @tick_us ->
            flush()

          noted != %{} and
              (now - box.sent >= @wait_us or
                 Process.info(self(), :message_queue_len) == {:message_queue_len, 0}) ->
            PlayerList.settle()
            throng = send_all(noted, box.throng)
            Process.put(@key, %{box | noted: %{}, sent: now, throng: throng})
            :ok

          true ->
            :ok
        end

      nil ->
        :ok
    end
  end

  @doc "Send all that is noted."
  def flush do
    case Process.get(@key) do
      %{noted: noted, held: held} = box when noted != %{} or held != %{} ->
        PlayerList.settle()

        # No place is in both.
        throng = held |> Map.merge(noted) |> send_all(box.throng)
        Process.put(@key, fresh(throng))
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
    %{number: number, noted: noted, held: held} = box = Process.get(@key)
    item = {number, message}

    box =
      cond do
        is_map_key(noted, to) ->
          %{box | noted: Map.update!(noted, to, &[item | &1])}

        box.throng and sight?(to, message) ->
          %{box | held: Map.update(held, to, [item], &[item | &1])}

        # In the order it was noted.
        true ->
          {before, held} = Map.pop(held, to, [])
          %{box | noted: Map.put(noted, to, [item | before]), held: held}
      end

    Process.put(@key, %{box | number: number + 1})
    :ok
  end

  # What a player does for others to see or hear, or where its connection has it now.
  defp sight?({:around, _, _}, {:event, {:player_packet, _, _, _, _}}), do: true
  defp sight?(_, {:event, {:sound, _, _, _, _}}), do: true
  defp sight?(_, {:player_out, [{:view, view}]}), do: not view.teleport_pending
  defp sight?(_, _), do: false

  # Places that share their audience share one list. Whether a player had a
  # throng around it, or still has if none was looked for.
  defp send_all(noted, throng) do
    {mail, most} =
      noted
      |> Enum.group_by(fn {to, _} -> shared(to) end, fn {_, list} -> Enum.reverse(list) end)
      |> Enum.reduce({%{}, nil}, fn {to, lists}, {mail, most} ->
        audience = audience(to)
        count = Enum.count(audience)
        list = lists |> messages() |> shared_by(count)

        mail =
          Enum.reduce(audience, mail, fn pid, mail ->
            case mail do
              %{^pid => more} -> %{mail | pid => [list | more]}
              _ -> Map.put(mail, pid, [list])
            end
          end)

        {mail, if(match?({:sections, _}, to), do: max(count, most || 0), else: most)}
      end)

    Enum.each(mail, fn {pid, lists} -> mail(pid, lists) end)
    if most, do: most >= @throng, else: throng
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
