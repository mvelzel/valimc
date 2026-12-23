defmodule Valimc.World.Section.Couriers do
  @moduledoc """
  Copper golems at chests (VMC-043m3): what the section tells its golems of
  the chests they are at (`views/1`, before their tick) and what they did
  there (`visited/3`, after it): lids held open, and items carried from or to
  a chest. The golems' own part is `mobs::golems::carry`.

  The section keeps `golem_chests`, `uuid => {chest, cells held open}`, which
  every tick's effects make anew: a golem says each tick which chest it is
  at. A chest in another section of the group is read and changed as hoppers
  do (`Machines.foreign_containers/2`); one outside the group, or locked,
  gets no view, and the golem gives it up.
  """
  import Valimc.World.Section
  alias Valimc.Blocks.{Chest, ItemTransfer, Lock}
  alias Valimc.Entity.{NativeBody, Store}
  alias Valimc.Native
  alias Valimc.World.{Containers, ContainerViewers, GameEvents}
  alias Valimc.World.Section.{Machines, Menus, Rules}

  # `TRANSPORTED_ITEM_MAX_STACK_SIZE`.
  @most 16
  # Longer than a golem holds a chest open: a lid whose golem is gone with
  # its section falls shut.
  @held 80

  @doc """
  `{uuid, chest, filled, takes, fits, others, locked}` of each golem's chest
  that can be read: whether it holds anything, whether it takes what the golem
  holds and all of it, how many others have it open and whether it is locked.
  """
  def views(%{golem_chests: golems} = state) when golems == %{}, do: {[], state}

  def views(state) do
    Enum.flat_map_reduce(state.golem_chests, state, fn {uuid, {cell, _}}, state ->
      state = ready(state, cell)

      case chest(state, cell) do
        {:ok, chest, cells} ->
          {filled, takes, fits} = seen(chest, held(state, uuid))
          others = cells |> Enum.map(&others(state, &1, uuid)) |> Enum.max()
          locked = Lock.locked?(Rules.container_entry(state, cell)[:lock])
          {[{uuid, cell, filled, takes, fits, others, locked}], state}

        :none ->
          {[], state}
      end
    end)
  end

  @doc "What a golem holding `hand` sees of `chest`: `{filled, takes, fits}`."
  def seen(chest, hand) do
    stacks = for stack <- Tuple.to_list(chest.slots), stack != nil, do: stack
    takes = hand != nil and (stacks == [] or Enum.any?(stacks, &(&1.item_id == hand.item_id)))
    {stacks != [], takes, takes and match?({_, nil}, put(chest, hand))}
  end

  @doc "Up to sixteen of the chest's first stack: `{chest, stack | nil}`."
  def take(%{slots: slots} = chest) do
    case Enum.find_index(Tuple.to_list(slots), & &1) do
      nil ->
        {chest, nil}

      slot ->
        stack = elem(slots, slot)
        count = min(stack.count, @most)
        left = if stack.count > count, do: %{stack | count: stack.count - count}
        {%{chest | slots: put_elem(slots, slot, left)}, %{stack | count: count}}
    end
  end

  @doc "`stack` into the chest: `{chest, what is left | nil}`."
  def put(chest, stack) do
    {chest, left, _} = ItemTransfer.add(chest, stack, :up)
    {chest, left}
  end

  @doc "What the golems among `steps` did at their chests."
  def visited(state, steps) do
    seen =
      for step <- steps,
          {:chest, cell, open} <- step.effects,
          %{entity: %{uuid: uuid}} <- [state.entities.store.entries[step.id]],
          do: {uuid, cell, open}

    if seen == [] and state.golem_chests == %{} do
      state
    else
      carried = for step <- steps, {:carry, cell, take} <- step.effects, do: {step.id, cell, take}
      state = Enum.reduce(carried, state, &carry/2)
      before = state.golem_chests

      now =
        Map.new(seen, fn {uuid, cell, open} ->
          {uuid, {cell, if(open, do: cells(state, cell), else: [])}}
        end)

      state =
        for lid <- changed(before, now), reduce: state, do: (state -> lid(state, lid, false))

      state = for lid <- changed(now, before), reduce: state, do: (state -> lid(state, lid, true))
      %{state | golem_chests: now}
    end
  end

  # The lids in `chests` that are not in `others`.
  defp changed(chests, others) do
    for {uuid, {_, [_ | _] = cells}} <- chests,
        not match?({_, ^cells}, others[uuid]),
        do: {uuid, cells}
  end

  # The chest a golem opened or let go of, in the sections it is in.
  defp lid(state, {uuid, cells}, open) do
    actor = with %{} = entry <- golem(state, uuid), do: GameEvents.source(entry)

    cells
    |> Enum.group_by(&route_of(state, &1))
    |> Enum.reduce(state, fn {key, cells}, state ->
      lids = {uuid, if(open, do: cells, else: []), state.game_tick + @held, actor}

      if key == state.key,
        do: hold(state, lids),
        else: %{state | sibling_effects: state.sibling_effects ++ [{key, {:golem_lids, lids}}]}
    end)
  end

  defp golem(state, uuid) do
    case Store.find(state.entities.store, uuid) do
      {:ok, {_, id, _}} -> state.entities.store.entries[id]
      _ -> nil
    end
  end

  @doc "A golem of the group holds these chests of the section open, or none any more."
  def hold(state, {uuid, cells, until, actor}) do
    change = ContainerViewers.hold(state.container_viewers, uuid, cells, until)
    GameEvents.acting(fn -> actor end, fn -> Rules.apply_container_viewers(state, change) end)
  end

  @doc "The lids whose golems are gone with their sections fall shut."
  def expire(state) do
    if ContainerViewers.expired?(state.container_viewers, state.game_tick),
      do:
        Rules.apply_container_viewers(
          state,
          ContainerViewers.expire(state.container_viewers, state.game_tick)
        ),
      else: state
  end

  # `pickUpItems` and `putDownItem`, of what the chest holds now.
  defp carry({id, cell, take}, state) do
    with %{native: ref, body: body} when ref != nil <- state.entities.store.entries[id],
         hand = NativeBody.equipment(body)[:mainhand],
         true <- take == (hand == nil),
         {:ok, chest, cells} <- chest(state, cell),
         {next, moved} = if(take, do: take(chest), else: put(chest, hand)),
         true <- next != chest,
         {:ok, state} <- commit(state, cells, next) do
      mob =
        cond do
          moved == nil -> %{}
          take -> %{equipment: %{mainhand: moved}, drop_chances: %{mainhand: 2.0}}
          true -> %{equipment: %{mainhand: moved}}
        end

      patch = if moved, do: %{mob: mob}, else: %{clear: [:mainhand]}
      {:ok, {_, events, {at, row}}} = Native.mob_section_patch(ref, id, patch)
      put_entities(state, Store.native_change(state.entities.store, id, at, row, events))
    else
      _ -> state
    end
  end

  defp commit(state, cells, next) do
    parts =
      case cells do
        [cell] -> %{cell => next}
        _ -> parts(state, next)
      end

    {own, foreign} = Enum.split_with(parts, fn {at, _} -> route_of(state, at) == state.key end)

    with {:ok, containers, content} <-
           Rules.put_container_entries(state.containers, Map.new(own)),
         {:ok, state} <- Machines.foreign_containers(state, Map.new(foreign)),
         do: {:ok, Machines.containers_moved(%{state | containers: containers}, content)}
  end

  defp parts(state, view) do
    Map.new(Containers.chest_parts(view), fn {at, slots} ->
      {at, %{Rules.container_entry(state, at) | slots: slots}}
    end)
  end

  # The chest at `cell`, both halves of a joined one, and its cells.
  defp chest(state, cell) do
    cells = cells(state, cell)

    if Enum.any?(cells, &busy?(state, &1)) do
      :none
    else
      case cells do
        [_, _] ->
          with {:ok, view} <- Containers.chest_view(cells, &Rules.container_entry(state, &1)),
               do: {:ok, view, cells},
               else: (_ -> :none)

        [_] ->
          case Rules.container_entry(state, cell) do
            %{rows: 3} = entry -> {:ok, entry, cells}
            _ -> :none
          end
      end
    end
  end

  defp busy?(state, cell) do
    key = route_of(state, cell)
    key != state.key and match?(%{busy: true}, state.siblings[key])
  end

  defp cells(state, cell) do
    case Rules.hopper_block(state, cell) do
      block when is_integer(block) ->
        Chest.positions(block, cell, &Rules.hopper_block(state, &1))

      _ ->
        [cell]
    end
  end

  # Loot rolls and an empty chest gets its entry when first looked into; a
  # sibling's does so for the next tick.
  defp ready(state, cell) do
    for at <- cells(state, cell), Rules.container_entry(state, at) == nil, reduce: state do
      state ->
        case route_of(state, at) do
          key when key == state.key ->
            Menus.read_container(state, at)

          key ->
            effect = {key, {:read_container, at}}
            %{state | sibling_effects: state.sibling_effects ++ [effect]}
        end
    end
  end

  defp held(state, uuid) do
    with %{body: body} <- golem(state, uuid), do: NativeBody.equipment(body)[:mainhand]
  end

  defp others(state, cell, uuid) do
    key = route_of(state, cell)

    viewers =
      if key == state.key,
        do: state.container_viewers,
        else: state.siblings[key][:container_viewers]

    if viewers, do: ContainerViewers.others(viewers, cell, uuid), else: 0
  end
end
