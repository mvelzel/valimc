defmodule Valimc.Data.TagClasses do
  @moduledoc """
  The tables of support, shape updates and placement for the tags in force
  (VMC-008b3).

  Those tables sort all states into classes by what a rule makes of them in one
  cell, under vanilla's tags. `priv/physics/tag_classes.json`
  (`TagClassOracle`) tells which tags each rule asks of which cell, and for a
  state that is in other ones than in vanilla which state of vanilla's the rule
  then treats the same: its stand-in. A state whose membership changed gets the
  class of its stand-in; the tables' rules and outcomes stay as they are. So a
  table grows only by the partitions a pack changes and the rules that use them.
  """
  alias Valimc.Data.Tags

  @doc "The tables `patch/5` works out again for other tags."
  def files,
    do:
      ~w(physics/placement.json physics/support.json worldgen/shapes.json worldgen/survival.json)

  @doc """
  `facts` of `file` under `tags`: `classes` is what `TagClassOracle` wrote, and
  `fluids` gives the registry id of a state's fluid.
  """
  def patch(file, facts, tags, classes, fluids) do
    count = facts["state_count"]

    cells =
      classes[file]
      |> Enum.group_by(&{&1["tags"], &1["donors"]})
      |> Enum.map(fn {{names, donors}, cells} ->
        {moved(names, donors, tags, classes["donors"], fluids), cells}
      end)
      |> Enum.reject(fn {moved, _} -> moved == %{} end)
      |> Enum.with_index()

    if cells == [] do
      facts
    else
      moved = Map.new(cells, fn {{moved, _}, id} -> {id, moved} end)
      cells = for {{_, cells}, id} <- cells, cell <- cells, do: {cell, {cell["offset"], id}}
      pools = %{moved: moved, count: count, fluids: fluids, seen: %{}, pool: %{}}
      tables(file, facts, cells, pools)
    end
  end

  # Each state that is not in the same of `names` as in vanilla, with its stand-in.
  defp moved(names, donors, tags, pool, fluids) do
    now = members(names, tags, fluids)
    vanilla = members(names, Tags.vanilla(), fluids)

    for state <- Enum.uniq(Map.keys(now) ++ Map.keys(vanilla)),
        member = Map.get(now, state, 0),
        member != Map.get(vanilla, state, 0),
        into: %{},
        do: {state, class(Enum.at(pool, Enum.at(donors, member)), state)}
  end

  # By state, bit i for the ith of `names`: tags of its block, or of its fluid.
  defp members(names, tags, fluids) do
    for {name, i} <- Enum.with_index(names), state <- states(name, tags, fluids), reduce: %{} do
      members -> Map.update(members, state, 2 ** i, &(&1 + 2 ** i))
    end
  end

  defp states("block/" <> name, tags, _fluids), do: Tags.block_states(tags, name)

  defp states("fluid/" <> name, tags, fluids) do
    ids = Tags.ids(tags, "fluid", name)
    for {fluid, state} <- Enum.with_index(Tuple.to_list(fluids)), fluid in ids, do: state
  end

  # ## The tables

  defp tables("worldgen/shapes.json", facts, cells, pools) do
    cells = by_state(cells, &{&1, &2["direction"]})
    pools = pools |> open(facts, "partitions") |> open(facts, "rules")

    {states, pools} =
      Enum.map_reduce(facts["states"], pools, fn [state | rules], pools ->
        {rules, pools} =
          rules
          |> Enum.with_index()
          |> Enum.map_reduce(pools, fn {rule, direction}, pools ->
            case cells[{state, direction}] do
              cells when is_list(cells) and rule >= 0 -> rule(pools, rule, cells)
              _ -> {rule, pools}
            end
          end)

        {[state | rules], pools}
      end)

    facts |> Map.put("states", states) |> close(pools, ~w(partitions rules))
  end

  # Decoration's: a rule for each run of states.
  defp tables("worldgen/survival.json", facts, cells, pools) do
    pools = pools |> open(facts, "partitions") |> open(facts, "rules")
    {states, pools} = runs(facts["states"], by_state(cells, fn s, _ -> s end), pools, &rule/3)
    facts |> Map.put("states", states) |> close(pools, ~w(partitions rules))
  end

  # Live play's: a profile for each, with a rule and what each side's neighbour overrides.
  defp tables("physics/support.json", facts, cells, pools) do
    pools = Enum.reduce(~w(partitions rules profiles), pools, &open(&2, facts, &1))
    {states, pools} = runs(facts["states"], by_state(cells, fn s, _ -> s end), pools, &profile/3)
    facts |> Map.put("states", states) |> close(pools, ~w(partitions rules profiles))
  end

  defp tables("physics/placement.json", facts, cells, pools) do
    cells =
      for {cell, change} <- cells, item <- cell["items"], reduce: %{} do
        items -> Map.update(items, item, [change], &[change | &1])
      end

    pools = pools |> open(facts, "partitions") |> open(facts, "nodes")

    {items, pools} =
      Enum.map_reduce(facts["items"], pools, fn [item, root | rest] = row, pools ->
        case cells[item] do
          nil ->
            {row, pools}

          cells ->
            {root, pools} = node(pools, root, Enum.sort(cells))
            {[item, root | rest], pools}
        end
      end)

    facts |> Map.put("items", items) |> close(pools, ~w(partitions nodes))
  end

  # What changes at the cells of each state, by the key `key` makes of it and its entry.
  defp by_state(cells, key) do
    for {cell, change} <- cells, [first, last] <- cell["states"], state <- first..last do
      {key.(state, cell), change}
    end
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {key, changes} -> {key, Enum.sort(changes)} end)
  end

  # Runs `[first, last, value]` of states, each state's value changed by `change`.
  defp runs(runs, cells, pools, change) do
    {values, pools} =
      for([first, last, value] <- runs, state <- first..last, do: {state, value})
      |> Enum.map_reduce(pools, fn {state, value}, pools ->
        case cells[state] do
          nil ->
            {{state, value}, pools}

          cells ->
            {value, pools} = change.(pools, value, cells)
            {{state, value}, pools}
        end
      end)

    runs =
      values
      |> Enum.reduce([], fn
        {state, value}, [[first, last, value] | runs] when last == state - 1 ->
          [[first, state, value] | runs]

        {state, value}, runs ->
          [[state, state, value] | runs]
      end)
      |> Enum.reverse()

    {runs, pools}
  end

  # ## What a change makes of a rule, a profile, a node or a partition: a new one, once

  defp rule(pools, rule, cells) do
    once(pools, "rules", {rule, cells}, fn facts, pools ->
      {partitions, pools} =
        facts["offsets"]
        |> Enum.zip(facts["partitions"])
        |> Enum.map_reduce(pools, fn {offset, partition}, pools ->
          partition(pools, partition, offset, cells)
        end)

      {%{facts | "partitions" => partitions}, pools}
    end)
  end

  @directions [[0, -1, 0], [0, 1, 0], [0, 0, -1], [0, 0, 1], [-1, 0, 0], [1, 0, 0]]

  defp profile(pools, profile, cells) do
    once(pools, "profiles", {profile, cells}, fn facts, pools ->
      {rule, pools} =
        case facts["rule"] do
          nil -> {nil, pools}
          rule -> rule(pools, rule, cells)
        end

      {overrides, pools} =
        Enum.map_reduce(facts["overrides"], pools, fn [direction, partition | codes], pools ->
          offset = Enum.at(@directions, direction)
          {partition, pools} = partition(pools, partition, offset, cells)
          {[direction, partition | codes], pools}
        end)

      {Map.merge(facts, %{"rule" => rule, "overrides" => overrides}), pools}
    end)
  end

  # A diagram's node; what is below zero is an outcome.
  defp node(pools, node, _cells) when node < 0, do: {node, pools}

  defp node(pools, node, cells) do
    once(pools, "nodes", {node, cells}, fn
      [0, input | children], pools ->
        {children, pools} = Enum.map_reduce(children, pools, &node(&2, &1, cells))
        {[0, input | children], pools}

      [1, x, y, z, partition | children], pools ->
        {partition, pools} = partition(pools, partition, [x, y, z], cells)
        {children, pools} = Enum.map_reduce(children, pools, &node(&2, &1, cells))
        {[1, x, y, z, partition | children], pools}
    end)
  end

  defp partition(pools, partition, offset, cells) do
    case for {^offset, id} <- cells, do: id do
      [] ->
        {partition, pools}

      ids ->
        once(pools, "partitions", {partition, ids}, fn facts, pools ->
          moved = ids |> Enum.map(&pools.moved[&1]) |> Enum.reduce(&Map.merge/2)
          {reclass(facts, moved, pools), pools}
        end)
    end
  end

  defp reclass(%{"runs" => runs, "fluids" => fluids}, moved, pools) do
    rows = List.to_tuple(fluids)

    # A coarse class of its own for each class a stand-in brings, whatever the fluid.
    {coarse, added} =
      Enum.map_reduce(moved, %{}, fn {state, donor}, added ->
        class = rows |> elem(class(runs, donor)) |> Enum.at(elem(pools.fluids, donor))
        added = Map.put_new(added, class, tuple_size(rows) + map_size(added))
        {{state, added[class]}, added}
      end)

    added = added |> Enum.sort_by(&elem(&1, 1)) |> Enum.map(&List.duplicate(elem(&1, 0), 5))
    %{"runs" => put(runs, coarse, pools.count), "fluids" => fluids ++ added}
  end

  # The tables of rules are as wide as vanilla's classes, also when no state is in the last.
  defp reclass(runs, moved, pools) do
    classes = for {state, donor} <- moved, do: {state, class(runs, donor)}
    most = runs |> tl() |> Enum.take_every(2) |> Enum.max()
    %{"runs" => put(runs, classes, pools.count), "classes" => most + 1}
  end

  # ## Runs `[first state, class, …]`

  defp class([_, class], _state), do: class
  defp class([_, class, next | _], state) when state < next, do: class
  defp class([_, _ | runs], state), do: class(runs, state)

  defp put(runs, classes, count) do
    starts = runs |> Enum.chunk_every(2) |> Map.new(fn [first, class] -> {first, class} end)

    # Behind a state with a new class its old run goes on.
    starts =
      for {state, _} <- classes, state + 1 < count, reduce: starts do
        starts -> Map.put_new(starts, state + 1, class(runs, state + 1))
      end

    classes
    |> Map.new()
    |> then(&Map.merge(starts, &1))
    |> Enum.sort()
    |> Enum.dedup_by(&elem(&1, 1))
    |> Enum.flat_map(&Tuple.to_list/1)
  end

  # ## Pools: a table's lists, with what is added

  defp open(pools, facts, name) do
    entries = List.to_tuple(facts[name])
    put_in(pools.pool[name], {entries, tuple_size(entries), []})
  end

  defp close(facts, pools, names) do
    for name <- names, reduce: facts do
      facts ->
        {_, _, added} = pools.pool[name]
        Map.update!(facts, name, &(&1 ++ Enum.reverse(added)))
    end
  end

  # The entry that `make` makes of entry `index` for `key`, made the first time it is asked;
  # what does not change stays the same entry.
  defp once(pools, name, {index, _} = key, make) do
    case pools.seen do
      %{{^name, ^key} => made} ->
        {made, pools}

      _ ->
        {entries, _, _} = pools.pool[name]
        entry = elem(entries, index)
        {made, pools} = make.(entry, pools)
        {made, pools} = if made == entry, do: {index, pools}, else: add(pools, name, made)
        {made, put_in(pools.seen[{name, key}], made)}
    end
  end

  defp add(pools, name, entry) do
    {entries, size, added} = pools.pool[name]
    {size, put_in(pools.pool[name], {entries, size + 1, [entry | added]})}
  end
end
