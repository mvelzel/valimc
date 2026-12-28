defmodule Valimc.World.Section.Machines do
  @moduledoc """
  A section's container machines as the block rules set them off: droppers,
  dispensers and crafters firing (VMC-049a, VMC-032c6), hoppers taking from
  containers and entities, and pistons and lids pushing entities. Their
  entries, drops and block changes commit through `Section.Rules`.
  """
  import Valimc.World.Section
  alias Valimc.Blocks.Dispensing
  alias Valimc.Data.Grid
  alias Valimc.Txn.Permits
  alias Valimc.World.Containers
  alias Valimc.World.Section.{Cargo, Composters, Dispensers, Rules}

  # The face of the block in front that a step out of a machine enters.
  @step_sides %{
    {0, 1, 0} => :down,
    {0, -1, 0} => :up,
    {0, 0, 1} => :north,
    {0, 0, -1} => :south,
    {1, 0, 0} => :west,
    {-1, 0, 0} => :east
  }

  @doc "The face of the block in front that a step out of a machine enters."
  def side(step), do: Map.fetch!(@step_sides, step)

  # Dispensers and droppers whose tick fired (VMC-049a, `DispenserBlock.
  # dispenseFrom`), in order; while a plan holds the item store they wait
  # for the next block phase, so what they make or take is never lost.
  def dispense(state, []), do: state

  def dispense(state, cells) do
    if planning?(state),
      do: %{state | dispense_backlog: state.dispense_backlog ++ cells},
      else: Enum.reduce(cells, state, &dispense_from(&2, &1))
  end

  def retry_dispense(%{dispense_backlog: []} = state), do: state

  def retry_dispense(state) do
    if planning?(state),
      do: state,
      else: dispense(%{state | dispense_backlog: []}, state.dispense_backlog)
  end

  defp dispense_from(state, position) do
    block = read_block(state, position)
    state = Valimc.World.Section.Menus.read_container(state, position)

    if Valimc.Blocks.Crafter.crafter?(block),
      do: craft_from(state, position, block),
      else: Dispensers.fire(state, position, block)
  end

  # `CrafterBlock.dispenseFrom` (VMC-032c6e): the grid's recipe crafts; the
  # block shows `crafting`, the result and each remainder go out of the
  # front, and every filled slot gives one. Without a recipe, event 1050.
  defp craft_from(state, position, block) do
    with %{kind: :crafter} = entry <- state.containers.entries[position],
         {:ok, name, result, remainders, next} <- Valimc.Blocks.Crafter.craft(entry) do
      crafting = Valimc.Blocks.Crafter.with_crafting(block, true)

      {state, _} =
        if crafting == block,
          do: {state, nil},
          else: Rules.rule_run(state, %{actions: [{:edit, position, block, crafting, nil, []}]})

      step = Valimc.Blocks.Crafter.front(block)
      data = Valimc.Blocks.Crafter.front_data(block)

      state =
        Enum.reduce(
          [result | remainders],
          state,
          &eject_crafted(&2, position, &1, step, {data, name})
        )

      # The grid gives its items after the result left, as vanilla shrinks it.
      current = state.containers.entries[position]

      if match?(%{kind: :crafter}, current),
        do:
          commit_entries(
            state,
            Map.put(state.containers.entries, position, %{
              current
              | slots: next.slots,
                ticks: next.ticks
            })
          ),
        else: state
    else
      :none -> level_events(state, [{position, 1050, 0}])
      _ -> state
    end
  end

  # `CrafterBlock.dispenseItem`: into the container in front (one at a
  # time into a crafter), what is left spawns out of the front with the
  # craft's sound (1049) and particles (2010).
  defp eject_crafted(state, {x, y, z} = position, stack, {dx, dy, dz} = step, {data, name}) do
    target = {x + dx, y + dy, z + dz}
    side = side(step)

    {state, rest} =
      case container_ahead(state, target) do
        nil ->
          case Cargo.at(state, target) do
            {nil, state} ->
              {state, stack}

            {entry, state} ->
              {next, rest, _woke} = fill_front(entry, stack, side, nil)
              {Cargo.put(state, entry.ref, next.slots), rest}
          end

        # One item, however many the recipe gives (`InputContainer.changed`).
        {:composter, target_block} ->
          case Composters.insert(state, target, target_block, stack, side) do
            {:ok, state} -> {state, shrink(stack)}
            :full -> {state, stack}
          end

        {:own, entry, target_block} ->
          {next, rest, woke} = fill_front(entry, stack, side, target_block)

          next =
            if woke and match?(%{kind: :hopper}, next),
              do: Valimc.Blocks.ItemTransfer.woken_cooldown(next, false),
              else: next

          {commit_entries(state, Map.put(state.containers.entries, target, next)), rest}

        {kind, key, entry, target_block} when kind in [:sibling, :joined] ->
          {_next, rest, _woke} = fill_front(entry, stack, side, target_block)

          case moved(stack, rest) do
            nil ->
              {state, rest}

            moved ->
              effect = {key, {:hopper_inserts, [{target, moved, side, nil}]}}
              {%{state | sibling_effects: state.sibling_effects ++ [effect]}, rest}
          end
      end

    if rest == nil do
      state
    else
      # Players whose box meets the 17 blocks about it.
      for %{uuid: uuid, box: {ax, ay, az, bx, by, bz}} <- state.player_bodies,
          ax < x + 9 and bx > x - 8 and ay < y + 9 and by > y - 8 and az < z + 9 and bz > z - 8,
          do: Valimc.Player.Advancements.trigger(uuid, :crafter_recipe_crafted, %{recipes: name})

      state
      |> thrown(position, step, rest)
      |> level_events([{position, 1049, 0}, {position, 2010, data}])
    end
  end

  defp fill_front(%{kind: :crafter} = entry, stack, side, block),
    do: fill_one(entry, stack, side, block, false)

  defp fill_front(entry, stack, side, block),
    do: Valimc.Blocks.ItemTransfer.add(entry, stack, side, block)

  defp fill_one(entry, nil, _side, _block, woke), do: {entry, nil, woke}

  defp fill_one(entry, stack, side, block, woke) do
    case Valimc.Blocks.ItemTransfer.add(entry, %{stack | count: 1}, side, block) do
      {next, nil, now} -> fill_one(next, shrink(stack), side, block, woke or now)
      _ -> {entry, stack, woke}
    end
  end

  defp moved(stack, nil), do: stack
  defp moved(%{count: count}, %{count: count}), do: nil
  defp moved(stack, rest), do: %{stack | count: stack.count - rest.count}

  def container_ahead(state, {x, _, z} = target) do
    block = Rules.hopper_block(state, target)
    key = Grid.region_key(Grid.chunk_key(x, z))

    entry =
      if key == state.key,
        do: state.containers.entries[target],
        else: get_in(state.siblings, [key, :containers]) |> then(&(&1 && &1.entries[target]))

    cond do
      block != nil and Valimc.Blocks.Composter.level(block) != nil ->
        {:composter, block}

      block == nil or entry == nil or not container_matches?(entry, block) ->
        nil

      Valimc.Blocks.Chest.ordinary?(block) and not Valimc.Blocks.Chest.single?(block) ->
        case joined_chest(state, target) do
          {:ok, view} -> {:joined, key, view, block}
          _ -> nil
        end

      key == state.key ->
        {:own, entry, block}

      true ->
        {:sibling, key, entry, block}
    end
  end

  defp container_matches?(%{cooking: _, kind: kind}, block),
    do: Valimc.Blocks.CookingBlocks.kind(block) == kind

  defp container_matches?(%{brewing: _}, block),
    do: Valimc.Blocks.block_entity(block) == :brewing_stand

  defp container_matches?(%{rows: 3}, block), do: Valimc.Blocks.block_entity(block) == :chest

  defp container_matches?(%{kind: kind, slots: _}, block),
    do: Valimc.Blocks.block_entity(block) == kind

  defp container_matches?(_, _), do: false

  defp shrink(%{count: 1}), do: nil
  defp shrink(stack), do: %{stack | count: stack.count - 1}

  def commit_entries(state, entries) do
    case Rules.put_container_entries(state.containers, entries) do
      {:ok, containers, content} -> containers_moved(%{state | containers: containers}, content)
      {:error, _} -> state
    end
  end

  # `DropItemDispenseBehavior.spawnItem`: `stack` out of the front, with its random push.
  def thrown(state, position, step, stack) do
    {{x, y, z}, velocity} = Dispensing.drop(position, step, &:rand.uniform/0)

    record = %{
      uuid: :crypto.strong_rand_bytes(16),
      x: x,
      y: y,
      z: z,
      stack: stack,
      motion: %Valimc.Entity.ItemMotionState{velocity: velocity, pickup_delay: 0}
    }

    adopt(state, [record])
  end

  def adopt(state, records) do
    if planning?(state),
      do: update_in(state.entities.dropped, &(&1 ++ records)),
      else: adopt_drops(state, records)
  end

  def level_events(state, events), do: Rules.release_effect(state, {:level_events, events})

  # A sibling section's hoppers' inserts into this section's containers
  # (VMC-049a); what no longer fits drops at the container, never lost.
  def hopper_inserts(state, [{target, stack, side, _}] = inserts) do
    case joined_chest(state, target) do
      {:ok, view} ->
        {view, rest, _} =
          Valimc.Blocks.ItemTransfer.add(view, stack, side, Rules.hopper_block(state, target))

        updates =
          Map.new(Containers.chest_parts(view), fn {at, slots} ->
            {at, %{Rules.container_entry(state, at) | slots: slots}}
          end)

        {own, foreign} =
          Enum.split_with(updates, fn {at, _} -> route_of(state, at) == state.key end)

        with {:ok, containers, content} <-
               Rules.put_container_entries(state.containers, Map.new(own)),
             {:ok, state} <- foreign_containers(state, Map.new(foreign)) do
          state = containers_moved(%{state | containers: containers}, content)

          spill_hopper_items(state, if(rest, do: [{target, rest}], else: []))
        else
          _ -> spill_hopper_items(state, [{target, stack}])
        end

      _ ->
        plain_hopper_inserts(state, inserts)
    end
  end

  def hopper_inserts(state, inserts), do: plain_hopper_inserts(state, inserts)

  defp plain_hopper_inserts(state, inserts) do
    {entries, spilled} =
      Valimc.World.Hoppers.receive(
        state.containers.entries,
        inserts,
        &Rules.hopper_block(state, &1),
        state.hopper_ticked
      )

    {state, spilled} =
      case Rules.put_container_entries(state.containers, entries) do
        {:ok, containers, content} ->
          {containers_moved(%{state | containers: containers}, content), spilled}

        {:error, _} ->
          {state, for({position, stack, _, _} <- inserts, do: {position, stack})}
      end

    spill_hopper_items(state, spilled)
  end

  defp spill_hopper_items(state, spilled) do
    records =
      for {{x, y, z}, stack} <- spilled,
          do: %{
            uuid: :crypto.strong_rand_bytes(16),
            x: x + 0.5,
            y: y + 0.5,
            z: z + 0.5,
            stack: stack
          }

    cond do
      records == [] ->
        state

      planning?(state) ->
        %{state | entities: %{state.entities | dropped: state.entities.dropped ++ records}}

      true ->
        adopt_drops(state, records)
    end
  end

  def joined_chest(state, at) do
    with block when is_integer(block) <- Rules.hopper_block(state, at),
         true <- Valimc.Blocks.Chest.ordinary?(block),
         [_, _] = parts <-
           Valimc.Blocks.Chest.positions(block, at, &Rules.hopper_block(state, &1)),
         do: Containers.chest_view(parts, &Rules.container_entry(state, &1)),
         else: (_ -> :none)
  end

  # Container entries of sibling sections replaced: `{:ok, state}` with the
  # effects, which the group applies in order once the section's call returns,
  # and the siblings as those leave them, which a later change in the call
  # starts from. All or none.
  def foreign_containers(state, entries) do
    entries
    |> Enum.group_by(fn {at, _} -> route_of(state, at) end)
    |> Enum.reduce_while({:ok, state}, fn {key, entries}, {:ok, acc} ->
      original = acc.siblings[key].containers

      case Rules.put_container_entries(original, Map.new(entries)) do
        {:ok, ^original, []} ->
          {:cont, {:ok, acc}}

        {:ok, next, content} ->
          effect = {key, {:container_entries, original, next, content}}
          siblings = Map.update!(acc.siblings, key, &%{&1 | containers: next})

          {:cont,
           {:ok, %{acc | siblings: siblings, sibling_effects: acc.sibling_effects ++ [effect]}}}

        error ->
          {:halt, error}
      end
    end)
  end

  # Viewers and permits learn of containers whose contents moved.
  def containers_moved(state, []), do: state

  def containers_moved(state, content) do
    state = %{
      state
      | permits:
          Permits.invalidate(state.permits, Map.new(content, &{&1, nil}), [:mining, :placement])
    }

    state = Rules.release_now(state, Enum.map(Enum.reverse(content), &{:container_changed, &1}))

    # A chiseled bookshelf a hopper or dropper filled or emptied shows its
    # slots (VMC-032c6b, `updateState`).
    Enum.reduce(content, state, fn position, state ->
      if match?(%{kind: :chiseled_bookshelf}, state.containers.entries[position]),
        do: Rules.bookshelf_state(state, position),
        else: state
    end)
  end
end
