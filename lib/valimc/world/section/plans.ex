defmodule Valimc.World.Section.Plans do
  @moduledoc """
  A section's one planned item change (`Txn` permits, durable before it applies)
  and the body steps that leave it: bodies that crossed a border move to a
  sibling section at once, or to another group through a handoff plan.
  """
  import Valimc.World.Section
  alias Valimc.Data.{Error, Grid}
  alias Valimc.Entity.{Body, Handoffs, ItemMerges, Store}
  alias Valimc.World.Section.Riding

  @handoff_plans [:item_handoff_in, :item_handoff_out, :item_merge_out, :item_handoff_clear]

  # Body steps by destination: this section, a sibling, or another group.
  def route_bodies(state, []), do: state

  def route_bodies(state, steps) do
    route = route_key(state)

    {local, borders} =
      Enum.split_with(steps, fn %{position: {x, _, z}} ->
        Grid.section(state.dimension, Grid.chunk_key(x, z)) == route
      end)

    state =
      Enum.reduce(Enum.chunk_every(local, 32), state, fn batch, acc ->
        case Store.advance(acc.entities.store, acc.key, acc.epoch, batch) do
          {:ok, store, _} -> %{acc | entities: %{acc.entities | store: store}}
          {:error, _} -> acc
        end
      end)

    {nearby, away} =
      borders
      |> Enum.group_by(fn %{position: {x, _, z}} ->
        Grid.section(state.dimension, Grid.chunk_key(x, z))
      end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.split_with(fn {destination, _} -> local_destination?(state, destination) end)

    # A vehicle and its riders cross together (VMC-046a2), to a section of
    # this group; another group's waits for the merge.
    nearby = for {destination, batch} <- nearby, do: {destination, ride_along(state, batch)}

    away =
      for {destination, batch} <- away,
          ridden = for(step <- batch, Riding.ridden?(state, step), do: step.position),
          # A stack steps at one position, and waits as one.
          batch = Enum.reject(batch, &(&1.position in ridden)),
          batch != [],
          do: {destination, batch}

    state =
      for {destination, batch} <- nearby, chunk <- stack_chunks(batch), reduce: state do
        acc -> move_to_sibling(acc, destination, chunk)
      end

    if away != [] and state.entities.store.ledger.outgoing == nil and state.entities.persistent do
      [{destination, batch} | _] = away
      [chunk | _] = stack_chunks(batch)
      deadline = System.monotonic_time(:millisecond) + 250
      # Native mobs it carries keep their section's fallback until it ends.
      handed = for %{native: true, id: id} <- chunk, do: id

      case plan_item_change(
             :item_handoff_out,
             {destination, chunk, deadline},
             nil,
             state
           ) do
        {:noreply, state} -> %{state | native_departing: handed}
        {:reply, _, state} -> state
      end
    else
      state
    end
  end

  defp ride_along(state, batch), do: batch ++ Riding.rider_steps(state, batch)

  # Steps in chunks of at most 32 that never split a riding stack: its
  # mobs step at their root vehicle's position (VMC-044e4), so equal
  # positions travel together (a stack larger than 32 alone).
  defp stack_chunks(steps) do
    steps
    |> Enum.group_by(& &1.position)
    |> Map.values()
    |> Enum.sort_by(fn [%{id: id} | _] -> id end)
    |> Enum.chunk_while(
      [],
      fn group, chunk ->
        if chunk != [] and length(chunk) + length(group) > 32,
          do: {:cont, chunk, group},
          else: {:cont, chunk ++ group}
      end,
      fn
        [] -> {:cont, []}
        chunk -> {:cont, chunk, []}
      end
    )
  end

  @doc """
  One entity moved by `step` (`Store.teleport_step/5`) however far: `{:ok,
  state}`, or `{error, state}` where it could not go. To another group's
  section it leaves by a handoff, which does not expire while it waits for a
  processor: who asked was told that it moved.
  """
  def teleport(%{entities: %{store: store}} = state, %{position: {x, _, z}} = step) do
    destination = Grid.section(state.dimension, Grid.chunk_key(x, z))

    cond do
      destination == route_key(state) ->
        case Store.advance(store, state.key, store.epoch, [step]) do
          {:ok, next, _} -> {:ok, put_entities(state, next)}
          error -> {error, state}
        end

      local_destination?(state, destination) ->
        # Shown gone here at once: a command may ask for it next.
        {:ok, publish_item_views(move_to_sibling(state, destination, [step]))}

      store.ledger.outgoing != nil or not state.entities.persistent ->
        {Error.retry(:item_handoff_busy), state}

      true ->
        case plan_item_change(:item_handoff_out, {destination, [step], nil}, nil, state) do
          {:noreply, next} -> {:ok, next}
          {:reply, reply, next} -> {reply, next}
        end
    end
  end

  # Store moving to a section of this group go there in the same group
  # commit (VMC-077j): withdrawn here, their hops counted as a handoff counts
  # them, and adopted there once this call returns, with a fresh tracker
  # (observers resync to the new epoch); no intent, no receipt.
  def move_to_sibling(state, {_, sx, sz}, steps) do
    with {:ok, moved, handles} <-
           Store.advance(state.entities.store, {sx, sz}, state.entities.store.epoch, steps),
         {:ok, store, records} <- Store.withdraw(moved, handles) do
      Valimc.Data.Metrics.add(:item_section_moves, length(records))

      # Native mobs (VMC-081d) leave their section whole.
      parcels =
        Store.native_parcels(
          moved,
          for(
            record <- records,
            Store.native_entry?(moved.entries[moved.uuids[record.uuid]]),
            do: moved.uuids[record.uuid]
          )
        )

      # Within one owner, carry the live body as the existing spawn/adopt
      # path does. Saving/reloading a record here would reset AI and combat
      # windows, and discard this tick's simulation fences.
      records =
        Enum.map(records, fn record ->
          id = moved.uuids[record.uuid]

          entry = moved.entries[id]

          record =
            Map.put(
              record,
              :entity_counters,
              Map.take(entry, [:idle, :lived, :aged_tick, :simulated_tick, :knot_checks])
            )

          case entry do
            %{body: %Body{} = body} -> Map.put(record, :spawn_body, body)
            %{native: ref} when ref != nil -> Map.put(record, :native_parcel, parcels[id])
            _ -> record
          end
        end)

      effect = {{sx, sz}, {:entities, state.key, records}}

      %{
        state
        | entities: %{state.entities | store: store},
          sibling_effects: state.sibling_effects ++ [effect]
      }
    else
      _ -> state
    end
  end

  # The planning slot (`:plan` job): a worker plans a durable mutation from
  # values while the owner keeps answering; `pending` (with the caller) is
  # what adopting the result needs. One tick's phases may each want the slot
  # (a cross merge out, then the auto merge after the move): the later waits.
  defp start_plan(state, pending, from, work) do
    if planning?(state),
      do: {:reply, Error.retry(:item_storage_busy), state},
      else: start_plan!(state, pending, from, work)
  end

  defp start_plan!(state, pending, from, work) do
    case start_job(state, :plan, work,
           supervisor: Valimc.ItemWorkers,
           deadline: 5000,
           data: pending |> Map.put(:from, from) |> Map.put(:base_store, state.entities.store)
         ) do
      {:ok, state} -> {:noreply, state}
      {:error, _} -> {:reply, Error.retry(:item_workers_busy), state}
    end
  end

  def plan_item_change(kind, request, from, state) do
    items = state.entities.store
    key = if kind in @handoff_plans, do: route_key(state), else: state.key

    acceptance_deadline =
      case kind do
        :item_handoff_out -> elem(request, 2)
        :pickup_admission -> elem(request, 2)
        :item_merge_out -> elem(request, 3)
        :item_merge -> elem(request, 1)
        _ -> nil
      end

    start_plan(
      state,
      %{kind: kind, acceptance_deadline: acceptance_deadline},
      from,
      fn -> item_plan(kind, items, key, request) end
    )
  end

  defp item_plan(:item_handoff_in, items, key, transfer) do
    case Handoffs.accept(items, key, transfer) do
      {:ok, next, result} when result in [:applied, :rejected] ->
        {:write, next, {:ok, result}}

      {:ok, _, result} ->
        {:reply, {:ok, result}}

      error ->
        error
    end
  end

  defp item_plan(:item_handoff_out, items, key, {destination, steps, _}) do
    with {:ok, next, request} <-
           Handoffs.depart(items, key, items.epoch, destination, steps),
         do: {:write, next, {:ok, request.sequence}}
  end

  defp item_plan(:item_merge_out, items, key, {donor, destination, target, _}) do
    with {:ok, next, request} <-
           Handoffs.depart_merge(items, key, items.epoch, donor, destination, target),
         do: {:write, next, {:ok, request.sequence}}
  end

  defp item_plan(:item_handoff_clear, items, key, {sequence, digest, result}) do
    with {:ok, next} <- Handoffs.finish(items, key, sequence, digest, result),
         do: {:write, next, {:ok, result}}
  end

  defp item_plan(:item_merge, items, _key, {pairs, _deadline}), do: merge_plan(items, pairs)

  defp merge_plan(items, pairs) do
    case ItemMerges.plan(items, items.epoch, pairs) do
      {:ok, ^items, changes} -> {:reply, {:ok, changes}}
      {:ok, next, changes} -> {:write, next, {:ok, changes}}
      error -> error
    end
  end
end
