defmodule Valimc.World.Tickets do
  @moduledoc """
  A region owner's chunk tickets (VMC-077e), after vanilla's `TicketType`.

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

  `:post_teleport` is the pre-26 vanilla type (vanilla now relies on the player's
  loading ticket after the move); here it keeps a teleport's destination loaded
  until the player's view ticket arrives.
  """

  import Bitwise
  alias Valimc.Data.Grid
  alias Valimc.World.SectionMonitor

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

  # The types without a timeout: their holder is watched.
  @lasting for {type, {nil, _, _}} <- @types, do: type

  # A ticket's chunks are bits of one integer, the section's chunk `{x, z}`
  # that of `x * size + z` within it. `loaded` and `ticking` count the loading
  # and the simulating tickets of each chunk, `held` has the bits of the
  # former, `simulated` is the set of the latter's chunks, and `due` the first
  # tick a ticket ends at: a ticket put or withdrawn costs only the chunks it
  # gained and lost, whoever else holds some (VMC-057b, VMC-100).
  defstruct entries: %{},
            monitors: %{},
            simulated: MapSet.new(),
            loaded: %{},
            ticking: %{},
            held: 0,
            section: nil,
            due: nil

  @size Grid.region_size()

  def types, do: Map.keys(@types)

  @doc "The tickets of a fresh owner at game tick `tick`: its admission's `:unknown` one."
  def new(tick),
    do: replace(%__MODULE__{}, {:admission, :unknown}, %{chunks: 0, expires: tick + 1})

  @doc """
  `holder` (a pid, or for a timed type any term) now holds a `type` ticket over `chunks`, replacing its
  previous one of that type; an empty list withdraws it.
  """
  def put(%__MODULE__{} = tickets, holder, type, chunks, tick)
      when is_map_key(@types, type) and is_list(chunks) and
             (is_pid(holder) or :erlang.element(1, :erlang.map_get(type, @types)) != nil) do
    {timeout, _, _} = @types[type]
    key = {holder, type}

    case chunks do
      [] ->
        tickets |> delete(key) |> release(holder)

      _ ->
        tickets = %{tickets | section: tickets.section || Grid.region_key(hd(chunks))}
        entry = %{chunks: bits(chunks, tickets.section, 0), expires: timeout && tick + timeout}
        tickets = replace(tickets, key, entry)
        if timeout, do: tickets, else: monitor(tickets, holder)
    end
  end

  @doc "A monitored holder went down: `{:ok, tickets}` without its tickets, or `:error`."
  def down(%__MODULE__{} = tickets, monitor) do
    case Enum.find(tickets.monitors, fn {_, ref} -> ref == monitor end) do
      {holder, _} ->
        tickets = Enum.reduce(@lasting, tickets, &delete(&2, {holder, &1}))
        {:ok, %{tickets | monitors: Map.delete(tickets.monitors, holder)}}

      nil ->
        :error
    end
  end

  @doc "Drop the tickets whose timeout ended by game tick `tick`."
  def expire(%__MODULE__{due: due} = tickets, tick) when due == nil or due > tick, do: tickets

  def expire(%__MODULE__{} = tickets, tick) do
    ended = for {key, entry} <- tickets.entries, entry.expires && entry.expires <= tick, do: key
    tickets = Enum.reduce(ended, tickets, &delete(&2, &1))

    due =
      for({_, %{expires: at}} when at != nil <- tickets.entries, do: at)
      |> Enum.min(fn -> nil end)

    %{tickets | due: due}
  end

  def empty?(%__MODULE__{entries: entries}), do: map_size(entries) == 0

  @doc "Whether a ticket holds `chunk`."
  def holds?(%__MODULE__{loaded: loaded, ticking: ticking}, chunk),
    do: is_map_key(loaded, chunk) or is_map_key(ticking, chunk)

  @doc "Whether any chunk ticks."
  def simulating?(%__MODULE__{simulated: simulated}), do: MapSet.size(simulated) > 0

  def simulated?(%__MODULE__{simulated: simulated}, chunk), do: MapSet.member?(simulated, chunk)

  @doc "Whether a loading ticket holds `chunk` (a generation's wants)."
  def loaded?(%__MODULE__{loaded: loaded}, chunk), do: is_map_key(loaded, chunk)

  @doc "Whether both hold the same chunks loaded, by however many tickets."
  def same_chunks?(%__MODULE__{held: old}, %__MODULE__{held: new}), do: old == new

  @doc """
  The tickets' section moved to another group process (VMC-077j): watch the
  holders from it.
  """
  def remonitor(%__MODULE__{} = tickets),
    do: %{tickets | monitors: Map.new(tickets.monitors, fn {h, _} -> {h, watch(tickets, h)} end)}

  defp monitor(tickets, holder) do
    if Map.has_key?(tickets.monitors, holder),
      do: tickets,
      else: %{tickets | monitors: Map.put(tickets.monitors, holder, watch(tickets, holder))}
  end

  defp watch(tickets, holder), do: SectionMonitor.watch(holder, tickets.section)

  # A holder without a lasting ticket is no longer watched.
  defp release(%{entries: entries} = tickets, holder) do
    if Enum.any?(@lasting, &is_map_key(entries, {holder, &1})) do
      tickets
    else
      {ref, monitors} = Map.pop(tickets.monitors, holder)
      if ref, do: Process.demonitor(ref, [:flush])
      %{tickets | monitors: monitors}
    end
  end

  defp delete(tickets, key), do: replace(tickets, key, nil)

  # The ticket `key` is `entry` from now on, or gone: the counts of the chunks
  # it gained and lost follow.
  defp replace(%{entries: entries} = tickets, {_, type} = key, entry) do
    {_, loads, ticks} = @types[type]
    old = if held = Map.get(entries, key), do: held.chunks, else: 0
    new = if entry, do: entry.chunks, else: 0

    entries = if entry, do: Map.put(entries, key, entry), else: Map.delete(entries, key)
    tickets = %{tickets | entries: entries, due: due(tickets.due, entry)}

    if old == new do
      tickets
    else
      lost = chunks(old &&& bnot(new), tickets.section)
      gained = chunks(new &&& bnot(old), tickets.section)
      tickets = if loads, do: load(tickets, gained, lost), else: tickets
      if ticks, do: simulate(tickets, gained, lost), else: tickets
    end
  end

  defp load(tickets, gained, lost) do
    loaded = count(tickets.loaded, gained, lost)
    gone = Enum.reject(lost, &is_map_key(loaded, &1))
    held = bits(gained, tickets.section, tickets.held) &&& bnot(bits(gone, tickets.section, 0))
    %{tickets | loaded: loaded, held: held}
  end

  defp simulate(tickets, gained, lost) do
    ticking = count(tickets.ticking, gained, lost)

    simulated =
      Enum.reduce(lost, tickets.simulated, fn chunk, set ->
        if is_map_key(ticking, chunk), do: set, else: MapSet.delete(set, chunk)
      end)

    %{tickets | ticking: ticking, simulated: Enum.reduce(gained, simulated, &MapSet.put(&2, &1))}
  end

  defp bits([], _section, bits), do: bits

  defp bits([{cx, cz} | rest], {sx, sz} = section, bits) do
    bit = 1 <<< ((cx - sx * @size) * @size + (cz - sz * @size))
    bits(rest, section, bits ||| bit)
  end

  # The chunks of `bits`, a row of the section at a time.
  defp chunks(0, _section), do: []
  defp chunks(bits, {sx, sz}), do: chunks(bits, sx * @size, sz * @size)

  defp chunks(0, _cx, _cz), do: []

  defp chunks(bits, cx, cz) do
    rest = chunks(bits >>> @size, cx + 1, cz)
    row(bits &&& (1 <<< @size) - 1, cx, cz, rest)
  end

  defp row(0, _cx, _cz, rest), do: rest

  defp row(row, cx, cz, rest) when (row &&& 1) == 1,
    do: [{cx, cz} | row(row >>> 1, cx, cz + 1, rest)]

  defp row(row, cx, cz, rest), do: row(row >>> 1, cx, cz + 1, rest)

  defp due(due, %{expires: at}) when at != nil and (due == nil or at < due), do: at
  defp due(due, _entry), do: due

  defp count(counts, gained, lost) do
    counts =
      Enum.reduce(gained, counts, fn chunk, acc -> Map.update(acc, chunk, 1, &(&1 + 1)) end)

    Enum.reduce(lost, counts, fn chunk, acc ->
      case acc do
        %{^chunk => 1} -> Map.delete(acc, chunk)
        %{^chunk => n} -> %{acc | chunk => n - 1}
      end
    end)
  end
end
