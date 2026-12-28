defmodule Valimc.World.ScheduledTicks do
  @moduledoc """
  A section's scheduled block ticks (VMC-066), shaped like vanilla's
  `LevelTicks`: one container per chunk, each ordered by trigger game tick,
  then priority (lower first), then scheduling order. A tick runs only in a
  chunk that ticks (`take_due/3` visits only those chunks' containers), so the
  ticks of chunks outside simulation are never touched until their chunk
  ticks. A (position, block) pair is scheduled at most once; a due tick runs
  only if the block at its position still matches. Like vanilla, nothing caps
  how many a section holds; at most #{65_536} run in one tick, the rest the next.
  Leaves that look at their distance again are held to #{2048} a tick (VMC-097e):
  a forest felled at once settles over some seconds, not in half a second a tick.

  Dues are stored relative to `shift`, so a section moving to a group on
  another game tick (`rebase/2`) keeps every delay without touching its ticks.
  A chunk's ticks are one record (`{:ticks, chunk}`, its container in order
  as `record/1` writes it, VMC-077w; `from_records/1` reads them back).
  Every change to a chunk's ticks puts the chunk in `dirty`, the journal its
  section's storage takes for the next frame (`take_dirty/1`, VMC-081h), so
  a frame costs the chunks that changed; freezing and thawing change no
  record and stay out of it.

  The containers of chunks outside simulation can be frozen (`freeze/2`): each
  becomes one off-heap binary that the owner's collections never copy, which
  matters for the fluid ticks generation leaves in every rendered chunk
  (VMC-081b). A frozen chunk thaws when it ticks or gets a tick.
  """

  import Bitwise

  @max_per_tick 65_536
  @max_leaves 2048
  @leaves Valimc.Blocks.Leaves.keys()

  # `frozen`: chunk => `{:frozen, count, binary}` of its container's entries.
  # `dirty`: the journal, chunk => true.
  defstruct containers: %{}, index: %{}, frozen: %{}, sequence: 0, shift: 0, dirty: %{}

  def new, do: %__MODULE__{}

  @doc "The chunks whose ticks changed since the last call (the journal), and the ticks without them."
  def take_dirty(%__MODULE__{dirty: dirty} = ticks) when map_size(dirty) == 0, do: {[], ticks}
  def take_dirty(%__MODULE__{dirty: dirty} = ticks), do: {Map.keys(dirty), %{ticks | dirty: %{}}}

  @doc "Chunk `chunk`'s record (`record/1`), frozen or not; nil when it has no ticks."
  def chunk_record(%__MODULE__{containers: containers, frozen: frozen}, chunk) do
    case containers do
      %{^chunk => container} ->
        record(container)

      _ ->
        case frozen do
          %{^chunk => container} -> record(container)
          _ -> nil
        end
    end
  end

  @doc "The chunks that hold ticks, frozen or not."
  def chunks(%__MODULE__{containers: containers, frozen: frozen}),
    do: Map.keys(containers) ++ Map.keys(frozen)

  def size(%__MODULE__{index: index, frozen: frozen}),
    do: map_size(index) + Enum.sum(for {_, {:frozen, n, _}} <- frozen, do: n)

  @doc "Whether `block` is pending at `position`."
  def scheduled?(%__MODULE__{index: index, frozen: frozen}, {x, _, z} = position, block) do
    Map.has_key?(index, {position, block}) or
      case Map.fetch(frozen, {x >>> 4, z >>> 4}) do
        {:ok, container} ->
          Enum.any?(entries(container), &match?({_, _, _, ^position, ^block}, &1))

        :error ->
          false
      end
  end

  @doc "Schedule `block` at `position` for game tick `due` (no-op if already scheduled)."
  def schedule(%__MODULE__{} = ticks, {x, _, z} = position, block, due, priority \\ 0)
      when is_integer(due) and is_integer(priority) do
    ticks = thaw(ticks, [{x >>> 4, z >>> 4}])

    if Map.has_key?(ticks.index, {position, block}) do
      {:ok, ticks}
    else
      entry = {due - ticks.shift, priority, ticks.sequence, position, block}
      chunk = {Integer.floor_div(x, 16), Integer.floor_div(z, 16)}

      containers =
        Map.update(ticks.containers, chunk, :gb_sets.singleton(entry), &:gb_sets.add(entry, &1))

      {:ok,
       %{
         ticks
         | containers: containers,
           index: Map.put(ticks.index, {position, block}, entry),
           sequence: ticks.sequence + 1,
           dirty: Map.put(ticks.dirty, chunk, true)
       }}
    end
  end

  @doc """
  Schedule many `{position, block, due, priority}` at once (a generated
  chunk's fluid and block ticks), in their order: each chunk's container is
  built once instead of tick by tick.
  """
  def schedule_all(%__MODULE__{} = ticks, entries) do
    ticks =
      if ticks.frozen == %{},
        do: ticks,
        else: thaw(ticks, Enum.uniq(for {{x, _, z}, _, _, _} <- entries, do: {x >>> 4, z >>> 4}))

    {added, index, sequence} =
      Enum.reduce(entries, {[], ticks.index, ticks.sequence}, fn {position, block, due, priority},
                                                                 {added, index, sequence} ->
        if Map.has_key?(index, {position, block}) do
          {added, index, sequence}
        else
          entry = {due - ticks.shift, priority, sequence, position, block}
          {[entry | added], Map.put(index, {position, block}, entry), sequence + 1}
        end
      end)

    add_entries(%{ticks | index: index, sequence: sequence}, added)
  end

  defp add_entries(ticks, []), do: ticks

  defp add_entries(ticks, added) do
    by_chunk =
      Enum.group_by(added, fn {_, _, _, {x, _, z}, _} ->
        {Integer.floor_div(x, 16), Integer.floor_div(z, 16)}
      end)

    containers =
      Enum.reduce(by_chunk, ticks.containers, fn {chunk, entries}, acc ->
        set = :gb_sets.from_list(entries)

        Map.update(acc, chunk, set, fn container ->
          if :gb_sets.size(container) >= :gb_sets.size(set),
            do: Enum.reduce(entries, container, &:gb_sets.add/2),
            else: :gb_sets.fold(&:gb_sets.add/2, set, container)
        end)
      end)

    dirty =
      Enum.reduce(by_chunk, ticks.dirty, fn {chunk, _}, acc -> Map.put(acc, chunk, true) end)

    %{ticks | containers: containers, dirty: dirty}
  end

  @doc """
  The ticks a delivery of generated chunks brings (`schedule_all/2`'s
  `entries`), leaving the containers of chunks outside `simulated` frozen
  as `schedule_all/2` then `freeze/2` would, without indexing the ticks of
  chunks that held none first (VMC-081c2): those are frozen at once.
  """
  def schedule_generated(%__MODULE__{} = ticks, entries, simulated) do
    held = fn chunk ->
      MapSet.member?(simulated, chunk) or Map.has_key?(ticks.containers, chunk) or
        Map.has_key?(ticks.frozen, chunk)
    end

    ticks =
      if ticks.frozen == %{},
        do: ticks,
        else: thaw(ticks, Enum.uniq(for {{x, _, z}, _, _, _} <- entries, do: {x >>> 4, z >>> 4}))

    # One numbering in the entries' order, as `schedule_all/2` gives; a pair
    # already scheduled keeps its tick and takes no number.
    {added, cold, index, sequence} =
      Enum.reduce(entries, {[], %{}, ticks.index, ticks.sequence}, fn
        {{x, _, z} = position, block, due, priority}, {added, cold, index, sequence} = acc ->
          if Map.has_key?(index, {position, block}) do
            acc
          else
            entry = {due - ticks.shift, priority, sequence, position, block}
            index = Map.put(index, {position, block}, entry)
            chunk = {x >>> 4, z >>> 4}

            if held.(chunk),
              do: {[entry | added], cold, index, sequence + 1},
              else: {added, Map.update(cold, chunk, [entry], &[entry | &1]), index, sequence + 1}
          end
      end)

    frozen =
      Enum.reduce(cold, ticks.frozen, fn {chunk, list}, acc ->
        list = Enum.sort(list)
        Map.put(acc, chunk, packed(list))
      end)

    # The index keeps only unfrozen ticks.
    index =
      if cold == %{},
        do: index,
        else: Map.drop(index, for({_, list} <- cold, {_, _, _, p, b} <- list, do: {p, b}))

    # Chunks frozen at once hold records too.
    dirty = Enum.reduce(cold, ticks.dirty, fn {chunk, _}, acc -> Map.put(acc, chunk, true) end)

    %{ticks | index: index, sequence: sequence, frozen: frozen, dirty: dirty}
    |> add_entries(added)
    |> freeze(simulated)
  end

  @doc "Whether `take_due/3` would take a tick, or thaw a chunk."
  def due?(%__MODULE__{containers: containers, frozen: frozen}, _tick, _chunks)
      when containers == %{} and frozen == %{},
      do: false

  def due?(%__MODULE__{} = ticks, tick, chunks) do
    stored = tick - ticks.shift

    Enum.any?(ticks.containers, fn {chunk, container} ->
      elem(:gb_sets.smallest(container), 0) <= stored and MapSet.member?(chunks, chunk)
    end) or Enum.any?(ticks.frozen, fn {chunk, _} -> MapSet.member?(chunks, chunk) end)
  end

  @doc """
  Remove and return the ticks due at or before `tick` in the `chunks` that
  tick, in vanilla order across them (at most #{65_536}); every other tick
  stays as it is.
  """
  def take_due(%__MODULE__{} = ticks, tick, chunks) do
    stored = tick - ticks.shift

    # Chunks that tick again thaw first.
    ticks =
      if ticks.frozen == %{},
        do: ticks,
        else: thaw(ticks, Enum.filter(chunks, &Map.has_key?(ticks.frozen, &1)))

    # Whichever is fewer: the chunks that tick, or those with ticks (VMC-077w).
    chunks =
      if is_struct(chunks, MapSet) and map_size(ticks.containers) < MapSet.size(chunks),
        do: Enum.filter(Map.keys(ticks.containers), &MapSet.member?(chunks, &1)),
        else: chunks

    {due, containers, dirty, _leaves} =
      Enum.reduce(chunks, {[], ticks.containers, ticks.dirty, @max_leaves}, fn chunk, acc ->
        {due, containers, dirty, leaves} = acc

        with %{^chunk => container} <- containers,
             {[_ | _] = taken, rest, leaves} <- take(container, stored, leaves, []) do
          containers =
            if :gb_sets.is_empty(rest),
              do: Map.delete(containers, chunk),
              else: Map.put(containers, chunk, rest)

          {taken ++ due, containers, Map.put(dirty, chunk, true), leaves}
        else
          _ -> acc
        end
      end)

    if due == [], do: {[], ticks}, else: take_run(%{ticks | dirty: dirty}, containers, due)
  end

  defp take_run(ticks, containers, due) do
    {run, later} = due |> Enum.sort() |> Enum.split(@max_per_tick)

    containers =
      Enum.reduce(later, containers, fn {_, _, _, {x, _, z}, _} = entry, acc ->
        chunk = {Integer.floor_div(x, 16), Integer.floor_div(z, 16)}
        Map.update(acc, chunk, :gb_sets.singleton(entry), &:gb_sets.add(entry, &1))
      end)

    keys = for {_, _, _, position, block} <- run, do: {position, block}

    {keys, %{ticks | containers: containers, index: Map.drop(ticks.index, keys)}}
  end

  # A chunk's ticks up to `stored`, but no more than `leaves` leaves: at one too
  # many the chunk waits, what comes after it too, as at vanilla's own limit.
  defp take(container, stored, leaves, acc) do
    if :gb_sets.is_empty(container) do
      {acc, container, leaves}
    else
      case :gb_sets.take_smallest(container) do
        {{due, _, _, _, key} = entry, rest} when due <= stored ->
          cond do
            not is_map_key(@leaves, key) -> take(rest, stored, leaves, [entry | acc])
            leaves > 0 -> take(rest, stored, leaves - 1, [entry | acc])
            true -> {acc, container, leaves}
          end

        _ ->
          {acc, container, leaves}
      end
    end
  end

  @doc """
  Freeze the containers of chunks not in `simulated`: their entries leave the
  index and the heap for one binary each. The same term when none is left.
  """
  def freeze(%__MODULE__{containers: containers} = ticks, simulated) do
    case for {chunk, _} <- containers, not MapSet.member?(simulated, chunk), do: chunk do
      [] ->
        ticks

      chunks ->
        Enum.reduce(chunks, ticks, fn chunk, acc ->
          list = :gb_sets.to_list(Map.fetch!(acc.containers, chunk))

          %{
            acc
            | containers: Map.delete(acc.containers, chunk),
              index: Map.drop(acc.index, for({_, _, _, p, b} <- list, do: {p, b})),
              frozen: Map.put(acc.frozen, chunk, packed(list))
          }
        end)
    end
  end

  defp thaw(%__MODULE__{frozen: frozen} = ticks, _chunks) when frozen == %{}, do: ticks

  defp thaw(ticks, chunks) do
    Enum.reduce(chunks, ticks, fn chunk, acc ->
      case Map.pop(acc.frozen, chunk) do
        {nil, _} ->
          acc

        {container, frozen} ->
          list = entries(container)

          index =
            Enum.reduce(list, acc.index, fn {_, _, _, p, b} = e, i -> Map.put(i, {p, b}, e) end)

          %{
            acc
            | frozen: frozen,
              index: index,
              containers: Map.put(acc.containers, chunk, :gb_sets.from_ordset(list))
          }
      end
    end)
  end

  defp packed(list), do: {:frozen, length(list), :erlang.term_to_binary(list)}

  # A container's entries in order, frozen or not.
  defp entries({:frozen, _, binary}), do: :erlang.binary_to_term(binary)
  defp entries(container), do: :gb_sets.to_list(container)

  @doc "Every chunk's container, frozen or not, for storage (`record/1` reads either)."
  def all_containers(%__MODULE__{containers: containers, frozen: frozen}),
    do: if(frozen == %{}, do: containers, else: Map.merge(containers, frozen))

  @doc "Continue at game tick `to` from game tick `from`: every due keeps its delay."
  def rebase(%__MODULE__{} = ticks, from, to), do: %{ticks | shift: ticks.shift + to - from}

  @doc """
  A chunk's stored ticks (the value of its `{:ticks, chunk}` record): its
  container in order, `[{due, priority, position, block}]`, dues relative to
  the `{:ticks, :shift}` record.
  """
  def record(container),
    do:
      for(
        {due, priority, _, position, block} <- entries(container),
        do: {due, priority, position, block}
      )

  @doc """
  The ticks of a section's `{:ticks, _}` records, in vanilla order across
  chunks (due, then priority; each chunk's own order is kept), frozen: a chunk's
  thaw as it ticks.
  """
  def from_records(records) do
    entries =
      for(
        {{:ticks, {_, _}}, list} <- records,
        {due, priority, pos, block} <- list,
        do: {pos, block, due, priority}
      )
      |> Enum.sort_by(fn {_, _, due, priority} -> {due, priority} end)
      |> Enum.uniq_by(fn {pos, block, _, _} -> {pos, block} end)
      |> Enum.with_index(fn {pos, block, due, priority}, n -> {due, priority, n, pos, block} end)

    frozen =
      entries
      |> Enum.group_by(fn {_, _, _, {x, _, z}, _} -> {x >>> 4, z >>> 4} end)
      |> Map.new(fn {chunk, list} -> {chunk, packed(list)} end)

    %{
      new()
      | frozen: frozen,
        sequence: length(entries),
        shift: Map.get(records, {:ticks, :shift}, 0)
    }
  end
end
