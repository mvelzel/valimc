defmodule Valimc.World.CookingRuntime do
  @moduledoc "Bounded cooking, brewing, campfire and crafter activity and proposals; simulation runs on workers, never the owner."
  alias Valimc.Blocks.CookingBlocks
  alias Valimc.Data.Grid
  alias Valimc.World.{BlockBatch, Chunk, CookingBatch}

  defstruct enabled: false,
            seen: nil,
            active: MapSet.new(),
            blocked: MapSet.new(),
            capacity: nil,
            retry_at: nil

  def capacity(items), do: {map_size(items.entries), items.ledger.outgoing}

  def due?(runtime, containers, edits, items, now, chunks \\ :all) do
    runtime.seen != {containers, edits, chunks} or any_eligible?(runtime.active, chunks) or
      (any_eligible?(runtime.blocked, chunks) and retry?(runtime, items, now))
  end

  def selection(runtime, containers, edits, items, now, chunks \\ :all) do
    selected =
      cond do
        runtime.seen != {containers, edits, chunks} -> :all
        retry?(runtime, items, now) -> MapSet.union(runtime.active, runtime.blocked)
        true -> runtime.active
      end

    case {selected, chunks} do
      {:all, :all} ->
        :all

      {:all, _} ->
        for {position, entry} <- containers.entries,
            CookingBatch.processor?(entry),
            eligible?(position, chunks),
            into: MapSet.new(),
            do: position

      {selected, _} ->
        MapSet.filter(selected, &eligible?(&1, chunks))
    end
  end

  @doc """
  Those of `selection` a worker has something to do for: any block changed
  nearby selects every processor of a section, and most stand cold.
  """
  def working(runtime, containers, edits, selection) do
    MapSet.filter(selection, fn position ->
      MapSet.member?(runtime.active, position) or MapSet.member?(runtime.blocked, position) or
        CookingBatch.awake?(containers.entries[position], Chunk.block_at(edits, position))
    end)
  end

  def eligible?(_position, :all), do: true
  def eligible?({x, _, z}, chunks), do: MapSet.member?(chunks, Grid.chunk_key(x, z))
  defp any_eligible?(positions, chunks), do: Enum.any?(positions, &eligible?(&1, chunks))

  def observed(runtime, containers, edits, chunks),
    do: %{runtime | seen: {containers, edits, chunks}}

  defp retry?(runtime, items, now),
    do: runtime.retry_at == nil or now >= runtime.retry_at or capacity(items) != runtime.capacity

  def plan(containers, items, key, edits, selection, blocked) do
    blocks =
      for {position, entry} <- containers.entries,
          CookingBatch.processor?(entry),
          into: %{},
          do: {position, Chunk.block_at(edits, position)}

    selected =
      for {position, block} <- blocks,
          if(selection == :all,
            do: CookingBatch.awake?(containers.entries[position], block),
            else: MapSet.member?(selection, position)
          ),
          into: %{},
          do: {position, block}

    with {:ok, plan} <- CookingBatch.plan(containers, items, key, selected),
         real = Map.reject(plan.changes, fn {position, block} -> blocks[position] == block end),
         {:ok, batch} <- prepare(real) do
      active =
        for {position, block} <- selected,
            not Map.has_key?(plan.refused, position),
            awake_after?(
              plan.containers.entries[position],
              Map.get(real, position, block)
            ),
            into: MapSet.new(),
            do: position

      held =
        if selection == :all,
          do: MapSet.new(),
          else:
            blocked
            |> MapSet.difference(selection)
            |> MapSet.intersection(MapSet.new(Map.keys(blocks)))

      content =
        Enum.filter(plan.changed, fn position ->
          before = containers.entries[position]
          after_entry = plan.containers.entries[position]

          CookingBatch.slots(before) != CookingBatch.slots(after_entry) or
            Map.get(before, :recipes) != Map.get(after_entry, :recipes)
        end)

      {:ok,
       Map.merge(plan, %{
         expected: selected,
         batch: batch,
         content: content,
         active: active,
         blocked: MapSet.union(held, MapSet.new(Map.keys(plan.refused)))
       })}
    end
  end

  def accepted(runtime, plan, containers, edits, items, now, chunks \\ :all) do
    %{
      runtime
      | seen: {containers, edits, chunks},
        active: plan.active,
        blocked: plan.blocked,
        capacity: capacity(items),
        retry_at: if(map_size(plan.refused) > 0, do: now + 1000, else: runtime.retry_at)
    }
  end

  @doc """
  Whether a processor's block change is its own: a furnace's lit, a brewing
  stand's bottles, a crafter's `crafting` ending (VMC-032c6e).
  """
  def lit_change?(original, replacement) do
    (CookingBlocks.kind(original) != nil and
       Enum.any?([true, false], &(CookingBlocks.lit(original, &1) == {:ok, replacement}))) or
      Valimc.Blocks.BrewingStand.bottles_change?(original, replacement) or
      (Valimc.Blocks.Crafter.crafter?(original) and
         Valimc.Blocks.Crafter.with_crafting(original, false) == replacement)
  end

  # A successful step leaves valid slots. Remaining heat must decrease next tick;
  # do not simulate that tick again just to rediscover the same active processor.
  defp awake_after?(%{cooking: %{burn_left: heat}}, _) when heat > 0, do: true
  defp awake_after?(%{brewing: %{brew_time: time}}, _) when time > 0, do: true
  defp awake_after?(entry, block), do: CookingBatch.awake?(entry, block)

  defp prepare(real) when map_size(real) == 0, do: {:ok, nil}
  defp prepare(real), do: BlockBatch.prepare(real)
end
