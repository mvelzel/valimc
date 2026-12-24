defmodule Valimc.World.Tickets do
  @moduledoc """
  A region owner's chunk tickets (VMC-077e), after vanilla 26.3's `TicketType`.

  Each holder (a process) holds at most one ticket of each type over chunks of the
  region. A ticket with a timeout lasts that many game ticks; one without lasts
  until withdrawn or until its holder exits (the owner monitors it). Loading tickets want their chunks
  generated (`RegionGeneration`; the order is generation's, VMC-077x1);
  simulation tickets make their chunks tick: scheduled and random block ticks,
  and the entities and cooking processors in those chunks. A fresh owner
  holds a one-tick `:unknown` ticket of its own admission. A region without
  tickets and without work in flight unloads after a delay (`RegionData`).

  | Type | Timeout (ticks) | Loads | Simulates |
  |---|---|---|---|
  | `:player_loading` (view and simulation) | none | yes | no |
  | `:player_simulation` | none | no | yes |
  | `:forced` | none | yes | yes |
  | `:portal` | 300 | yes | yes |
  | `:post_teleport` | 5 | yes | yes |
  | `:player_spawn` | 20 | yes | no |
  | `:raid_omen` | 20 | yes | no |
  | `:ender_pearl` | 40 | yes | no |
  | `:pearl_flight` | 40 | no | yes |
  | `:portal_area` | 300 | yes | no |
  | `:spawn_search` | 1 | yes | no |
  | `:unknown` | 1 | yes | no |

  `:raid_omen` keeps a section a Raid Omen from another group lands in
  loaded while it applies (VMC-044e2); vanilla needs none.

  A pearl in flight and a portal's arrival hold theirs themselves
  (`Valimc.World.Hold`, VMC-097h): the last three are the rings of vanilla's
  `ENDER_PEARL` and `PORTAL` tickets whose level only loads or only ticks.

  `:post_teleport` is the pre-26 vanilla type (26.3 relies on the player's
  loading ticket after the move); here it keeps a teleport's destination loaded
  until the player's view ticket arrives.
  """

  @types %{
    player_loading: {nil, true, false},
    player_simulation: {nil, false, true},
    forced: {nil, true, true},
    portal: {300, true, true},
    post_teleport: {5, true, true},
    player_spawn: {20, true, false},
    raid_omen: {20, true, false},
    ender_pearl: {40, true, false},
    pearl_flight: {40, false, true},
    portal_area: {300, true, false},
    spawn_search: {1, true, false},
    unknown: {1, true, false}
  }

  defstruct entries: %{}, monitors: %{}, simulated: MapSet.new()

  def types, do: Map.keys(@types)

  @doc "The tickets of a fresh owner at game tick `tick`: its admission's `:unknown` one."
  def new(tick),
    do: %__MODULE__{
      entries: %{
        {:admission, :unknown} => %{chunks: MapSet.new(), expires: tick + 1}
      }
    }

  @doc """
  `holder` (a pid, or for a timed type any term) now holds a `type` ticket over `chunks`, replacing its
  previous one of that type; an empty list withdraws it.
  """
  def put(%__MODULE__{} = tickets, holder, type, chunks, tick)
      when is_map_key(@types, type) and is_list(chunks) and
             (is_pid(holder) or :erlang.element(1, :erlang.map_get(type, @types)) != nil) do
    tickets =
      case chunks do
        [] ->
          %{tickets | entries: Map.delete(tickets.entries, {holder, type})}

        _ ->
          {timeout, _, _} = @types[type]

          entry = %{chunks: MapSet.new(chunks), expires: timeout && tick + timeout}

          tickets = %{tickets | entries: Map.put(tickets.entries, {holder, type}, entry)}
          if timeout, do: tickets, else: monitor(tickets, holder)
      end

    tickets |> demonitor_unused() |> simulated(type)
  end

  @doc "A monitored holder went down: `{:ok, tickets}` without its tickets, or `:error`."
  def down(%__MODULE__{} = tickets, monitor) do
    case Enum.find(tickets.monitors, fn {_, ref} -> ref == monitor end) do
      {holder, _} ->
        entries =
          Map.reject(tickets.entries, fn {{h, _}, entry} ->
            h == holder and entry.expires == nil
          end)

        tickets = %{tickets | entries: entries, monitors: Map.delete(tickets.monitors, holder)}
        {:ok, %{tickets | simulated: simulating(entries)}}

      nil ->
        :error
    end
  end

  @doc "Drop the tickets whose timeout ended by game tick `tick`."
  def expire(%__MODULE__{} = tickets, tick) do
    entries =
      Map.reject(tickets.entries, fn {_, entry} -> entry.expires && entry.expires <= tick end)

    if map_size(entries) == map_size(tickets.entries),
      do: tickets,
      else: %{demonitor_unused(%{tickets | entries: entries}) | simulated: simulating(entries)}
  end

  def empty?(%__MODULE__{entries: entries}), do: map_size(entries) == 0

  @doc "Whether a ticket holds `chunk`."
  def holds?(%__MODULE__{entries: entries}, chunk),
    do: Enum.any?(entries, fn {_, entry} -> MapSet.member?(entry.chunks, chunk) end)

  @doc "Whether any chunk ticks."
  def simulating?(%__MODULE__{simulated: simulated}), do: MapSet.size(simulated) > 0

  def simulated?(%__MODULE__{simulated: simulated}, chunk), do: MapSet.member?(simulated, chunk)

  @doc "The loading tickets' chunk sets (a generation's wants)."
  def loading(%__MODULE__{entries: entries}) do
    for {{_, type}, entry} <- entries, elem(@types[type], 1), do: entry.chunks
  end

  @doc """
  The tickets' section moved to another group process (VMC-077j): watch the
  holders from it.
  """
  def remonitor(%__MODULE__{} = tickets),
    do: %{tickets | monitors: Map.new(tickets.monitors, fn {h, _} -> {h, Process.monitor(h)} end)}

  defp monitor(tickets, holder) do
    if Map.has_key?(tickets.monitors, holder),
      do: tickets,
      else: %{tickets | monitors: Map.put(tickets.monitors, holder, Process.monitor(holder))}
  end

  defp demonitor_unused(tickets) do
    holders = for {{h, _}, %{expires: nil}} <- tickets.entries, into: MapSet.new(), do: h

    {kept, gone} = Map.split_with(tickets.monitors, fn {h, _} -> MapSet.member?(holders, h) end)
    for {_, ref} <- gone, do: Process.demonitor(ref, [:flush])
    %{tickets | monitors: kept}
  end

  defp simulated(tickets, type) do
    if elem(@types[type], 2),
      do: %{tickets | simulated: simulating(tickets.entries)},
      else: tickets
  end

  defp simulating(entries) do
    for {{_, type}, entry} <- entries,
        elem(@types[type], 2),
        chunk <- entry.chunks,
        into: MapSet.new(),
        do: chunk
  end
end
