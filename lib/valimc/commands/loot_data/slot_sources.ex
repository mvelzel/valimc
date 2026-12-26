defmodule Valimc.Commands.LootData.SlotSources do
  @moduledoc """
  Slot sources (`SlotSources`): slots a file or a command picks, by number, by what
  is in them, up to a limit, or inside the items of others.

  `slots/2` turns a source into a plain tree over the slots of holders,
  `{:slots, holder, numbers}`. What is in those the caller has asked for first
  (`held/1` names them), and hands over as `%{{holder, number} => stack}` without
  the slots a holder does not have; `replace/3` and `modify/3` give back what is in
  them after. So everything here runs where the command does.

  The counters of limits (`SlotSelector`) go along with the slots in a `state`,
  since one limit counts over several targets.
  """
  import Valimc.Protocol.DataFields
  alias Valimc.Commands.LootData
  alias Valimc.Commands.LootData.{Context, Draws, Modifiers, Stacks}
  alias Valimc.Protocol.ItemPredicate, as: Items
  alias Valimc.Menus.{Bundle, SlotRanges}
  alias Valimc.Protocol.ItemStack

  @most %{"minecraft:container" => 256, "minecraft:charged_projectiles" => 1024}

  # ## Reading

  @doc "A slot source or the name of one."
  def read(tag), do: holder!(tag, :slot_source, &direct/1)

  @doc "A slot source written out, or a list of them."
  def direct({:list, _} = tag), do: {:group, holders!(tag, :slot_source, &typed/1)}
  def direct(tag), do: typed(tag)

  defp typed(tag) do
    {kind, fields} = typed!(tag)
    source = fn -> required!(fields, "slot_source", &read/1) end

    case kind do
      "group" ->
        {:group,
         required!(fields, "terms", &holders!(&1, :slot_source, fn tag -> typed(tag) end))}

      "filtered" ->
        {:filtered, source.(), required!(fields, "item_filter", &Items.read/1)}

      "limit_slots" ->
        {:limited, source.(), required!(fields, "limit", &int!(&1, 1..2_147_483_647))}

      "slot_range" ->
        {:range, optional!(fields, "source", "container", &holder/1),
         required!(fields, "slots", &numbers!/1)}

      "contents" ->
        {:contents, source.(), required!(fields, "component", &Modifiers.holding!/1)}

      "empty" ->
        {:group, []}

      _ ->
        refuse!("there is no slot source #{kind}")
    end
  end

  defp holder({:string, "container"}), do: "container"
  defp holder(tag), do: Context.holder!(tag)

  defp numbers!(tag) do
    name = string!(tag)
    SlotRanges.slots(name) || refuse!("there are no slots #{name}")
  end

  # ## The slots

  @doc "`SlotSource.provide`: the slots of the holders `there`, which there are."
  def slots(source, there) do
    Draws.step()

    case source do
      {:ref, _, id} ->
        :slot_source |> LootData.fetch!(id) |> slots(there)

      {:group, terms} ->
        {:group, for(term <- LootData.elements(terms), do: slots(term, there))}

      {:range, holder, numbers} ->
        if holder in there, do: {:slots, holder, numbers}, else: {:group, []}

      {kind, source, argument} ->
        {kind, slots(source, there), argument}
    end
  end

  @doc "The numbers of the slots `tree` asks for, by holder."
  def held(tree) do
    tree
    |> leaves()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {holder, numbers} -> {holder, numbers |> Enum.concat() |> Enum.uniq()} end)
  end

  defp leaves({:slots, holder, numbers}), do: [{holder, numbers}]
  defp leaves({:group, trees}), do: Enum.flat_map(trees, &leaves/1)
  defp leaves({_kind, tree, _argument}), do: leaves(tree)

  @doc "`SlotCollection.itemCopies`, empty ones among them."
  def items({:slots, holder, numbers}, held) do
    for number <- numbers, {:ok, stack} <- [Map.fetch(held, {holder, number})], do: whole(stack)
  end

  def items({:group, trees}, held), do: Enum.flat_map(trees, &items(&1, held))

  def items({:filtered, tree, test}, held),
    do: for(stack <- items(tree, held), Items.passes?(test, stack), do: stack)

  def items({:limited, tree, limit}, held), do: tree |> items(held) |> Enum.take(limit)

  def items({:contents, tree, component}, held) do
    for stack <- items(tree, held),
        not Stacks.empty?(stack),
        item <- Stacks.contents(stack, component) || [],
        do: item
  end

  defp whole(nil), do: Stacks.air()
  defp whole(stack), do: stack

  @doc "`items/2` of a source that a table reads: those of the entities and the block it knows."
  def of(source, context) do
    there = Map.keys(Map.get(context, :entities, %{}))
    there = if context[:block_entity], do: ["block_entity" | there], else: there
    tree = slots(source, there)

    held =
      for {holder, numbers} <- held(tree),
          {number, stack} <- Context.held(context, holder, numbers),
          into: %{},
          do: {{holder, number}, stack}

    items(tree, held)
  end

  # ## Changing them

  @doc "A state of `held` with a selector for all slots, whose count `selected/1` tells."
  def state(held), do: %{held: held, counts: %{0 => 0}, set: []}

  @doc "Another target's slots, with the counts so far."
  def next(state, held), do: %{state | held: held, set: []}

  @doc "How many slots were selected so far."
  def selected(state), do: state.counts[0]

  @doc """
  Puts `items` into the slots of `tree` one after the other, `rest` what comes
  after the last: `:none`, `:cycle` or `:air` (`ItemProvider`). Gives how many times a
  slot was set and the state: the slots set in `state.set`, what is in them in `state.held`.
  """
  def replace(tree, {items, rest}, state) do
    {done, _, state} = place(tree, {items, items, rest}, {[], [{0, nil}]}, state)
    {done, state}
  end

  @doc "Puts what `change` makes of each stack into the slots of `tree` that hold one; gives as `replace/3`."
  def modify(tree, change, state) do
    full = fn stack -> not Stacks.empty?(stack) end

    {_, state} =
      visit(tree, {[full], [{0, nil}]}, {0, state}, fn stack, state ->
        {change.(stack), true, state}
      end)

    {length(state.set), state}
  end

  # A selector is its tests and its counters, each with its limit (`SlotSelector`): the
  # limits of one counter are one, the smallest.
  defp select({tests, counters}, stack, state) do
    if Enum.all?(counters, fn {id, limit} -> limit == nil or state.counts[id] < limit end) and
         Enum.all?(tests, & &1.(stack)) do
      counts =
        Enum.reduce(counters, state.counts, fn {id, _}, c -> Map.update!(c, id, &(&1 + 1)) end)

      {true, %{state | counts: counts}}
    else
      {false, state}
    end
  end

  defp filtered({tests, counters}, test),
    do: {[(&Items.passes?(test, &1)) | tests], counters}

  # Any selector that counts goes on with its own count, though with the smaller limit.
  defp limited({tests, [{id, now}]}, limit, state),
    do: {{tests, [{id, min(now || limit, limit)}]}, state}

  defp limited({tests, []}, limit, state) do
    id = map_size(state.counts)
    {{tests, [{id, limit}]}, put_in(state.counts[id], 0)}
  end

  # ---- Replacing: `{successes, items, state}` ----

  defp place({:slots, holder, numbers}, items, selector, state) do
    Enum.reduce(numbers, {0, items, state}, fn number, {done, items, state} ->
      case state.held do
        %{{^holder, ^number} => stack} ->
          put({holder, number}, stack, items, selector, state, done)

        _ ->
          {done, items, state}
      end
    end)
  end

  defp place({:group, trees}, items, selector, state) do
    Enum.reduce(trees, {0, items, state}, fn tree, {done, items, state} ->
      {more, items, state} = place(tree, items, selector, state)
      {done + more, items, state}
    end)
  end

  defp place({:filtered, tree, test}, items, selector, state),
    do: place(tree, items, filtered(selector, test), state)

  defp place({:limited, tree, limit}, items, selector, state) do
    {selector, state} = limited(selector, limit, state)
    place(tree, items, selector, state)
  end

  # Every item of the slots, whatever the selector says of it, whose own it is.
  defp place({:contents, tree, component}, items, selector, state) do
    {{done, items}, state} =
      visit(tree, {[], []}, {{0, items}, state}, fn stack, {{done, items}, state} ->
        {stack, more, items, state} = refill(stack, component, items, selector, state)
        {stack, false, {{done + more, items}, state}}
      end)

    {done, items, state}
  end

  defp put(slot, stack, items, selector, state, done) do
    with item when item != nil <- peek(items),
         {true, state} <- select(selector, whole(stack), state) do
      {done + 1, advance(items), written(state, slot, item)}
    else
      nil -> {done, items, state}
      {false, state} -> {done, items, state}
    end
  end

  defp written(state, slot, stack),
    do: %{state | held: Map.put(state.held, slot, Stacks.present(stack)), set: [slot | state.set]}

  # `ItemProvider`: the items left, all of them and what comes after.
  defp peek({[item | _], _, _}), do: item
  defp peek({[], [_ | _] = all, :cycle}), do: hd(all)
  defp peek({[], _, :air}), do: Stacks.air()
  defp peek(_), do: nil

  defp advance({[_ | left], all, rest}), do: {left, all, rest}
  defp advance({[], [_ | left] = all, :cycle}), do: {left, all, :cycle}
  defp advance(items), do: items

  # `GrowableMutableContainer.replaceSlotItems` of the items in `component`.
  defp refill(stack, component, items, selector, state) do
    before = inside(stack, component)

    {held, {done, items, state}} =
      before
      |> Enum.with_index()
      |> Enum.reduce({before, {0, items, state}}, fn {item, at}, {held, {done, items, state}} ->
        with next when next != nil <- peek(items),
             {true, state} <- select(selector, item, state) do
          case set_inside(component, held, at, next) do
            # What a bundle does not take is used up all the same.
            :error -> {held, {done, advance(items), state}}
            held -> {held, {done + 1, advance(items), state}}
          end
        else
          {false, state} -> {held, {done, items, state}}
          nil -> {held, {done, items, state}}
        end
      end)

    {held, done, items, state} = grow(component, held, done, items, selector, state)

    # Nothing keeps what an empty slot would hold.
    stack = if Stacks.empty?(stack), do: stack, else: stored(stack, component, held)
    {stack, done, items, state}
  end

  defp grow(component, held, done, items, selector, state) do
    with true <- peek(items) != nil and room?(component, held),
         {true, state} <- select(selector, Stacks.air(), state) do
      Draws.step()
      items = if component == "minecraft:container", do: items, else: next_full(items)
      item = peek(items)

      case item && set_inside(component, held, length(held), item) do
        none when none in [nil, :error] -> {held, done, items, state}
        held -> grow(component, held, done + 1, advance(items), selector, state)
      end
    else
      _ -> {held, done, items, state}
    end
  end

  # The items `component` holds as a selector sees them: a bundle's alike ones as one.
  defp inside(stack, component) do
    held = if Stacks.empty?(stack), do: [], else: Stacks.contents(stack, component) || []
    if component == "minecraft:bundle_contents", do: merged(held), else: held
  end

  # `items` with `item` at an index or after the last, or `:error` for a bundle it
  # makes too full.
  defp set_inside(component, items, at, item) do
    next = if at < length(items), do: List.replace_at(items, at, item), else: items ++ [item]

    if component != "minecraft:bundle_contents" or Stacks.empty?(item) or
         (Bundle.fits?(item) and full?(next, &<=/2)),
       do: next,
       else: :error
  end

  defp room?("minecraft:bundle_contents", held), do: full?(held, &</2)
  defp room?(component, held), do: length(held) < @most[component]

  defp full?(items, compare) do
    case items |> Enum.reject(&Stacks.empty?/1) |> Bundle.weight() do
      {n, d} -> compare.(n, d)
      :error -> false
    end
  end

  # `findNextNonEmpty`
  defp next_full({left, all, rest}) do
    case Enum.drop_while(left, &Stacks.empty?/1) do
      [] when rest == :cycle -> {Enum.drop_while(all, &Stacks.empty?/1), all, rest}
      [] when rest == :air -> {[], all, :none}
      left -> {left, all, rest}
    end
  end

  defp stored(stack, "minecraft:bundle_contents" = component, held),
    do: Stacks.keep_contents(stack, component, held |> Enum.reject(&Stacks.empty?/1) |> merged())

  defp stored(stack, component, held), do: Stacks.with_contents(stack, component, held)

  # Alike items of a bundle become one again, where the later of them is.
  defp merged(items) do
    items
    |> Enum.reverse()
    |> Enum.reduce([], fn item, merged ->
      case Enum.split_while(merged, &(not alike?(&1, item))) do
        {before, [same | rest]} -> before ++ [%{same | count: same.count + item.count} | rest]
        _ -> merged ++ [item]
      end
    end)
    |> Enum.reverse()
  end

  defp alike?(a, b),
    do: ItemStack.identity_key(%{a | count: 1}) == ItemStack.identity_key(%{b | count: 1})

  # ---- Modifying ----

  # Runs `fun.(stack, state)` for each slot selected, `{stack, set, state}`: the slot
  # holds the stack after, and was set by it or only changed inside.
  defp visit({:slots, holder, numbers}, selector, state, fun) do
    Enum.reduce(numbers, state, fn number, {own, slots} = state ->
      with %{{^holder, ^number} => stack} <- slots.held,
           {true, slots} <- select(selector, whole(stack), slots) do
        {next, set, state} = fun.(whole(stack), {own, slots})
        put_slot(state, {holder, number}, next, set)
      else
        {false, slots} -> {own, slots}
        _ -> state
      end
    end)
  end

  defp visit({:group, trees}, selector, state, fun),
    do: Enum.reduce(trees, state, &visit(&1, selector, &2, fun))

  defp visit({:filtered, tree, test}, selector, state, fun),
    do: visit(tree, filtered(selector, test), state, fun)

  defp visit({:limited, tree, limit}, selector, {own, slots}, fun) do
    {selector, slots} = limited(selector, limit, slots)
    visit(tree, selector, {own, slots}, fun)
  end

  defp visit({:contents, tree, component}, selector, state, fun) do
    visit(tree, {[], []}, state, fn stack, state ->
      if Stacks.empty?(stack) do
        {stack, false, state}
      else
        before = inside(stack, component)

        {items, state} =
          before
          |> Enum.with_index()
          |> Enum.reduce({before, state}, fn {_, at}, {items, {own, slots}} ->
            item = Enum.at(items, at)

            case select(selector, item, slots) do
              {true, slots} ->
                {next, set, state} = fun.(item, {own, slots})
                put_inside(set_inside(component, items, at, next), items, set, state)

              {false, slots} ->
                {items, {own, slots}}
            end
          end)

        {stored(stack, component, items), false, state}
      end
    end)
  end

  defp put_inside(:error, items, _set, state), do: {items, state}
  defp put_inside(items, _before, false, state), do: {items, state}

  defp put_inside(items, _before, true, {own, slots}),
    do: {items, {own, %{slots | set: [:inside | slots.set]}}}

  defp put_slot({own, slots}, slot, stack, true), do: {own, written(slots, slot, stack)}

  defp put_slot({own, slots}, slot, stack, false),
    do: {own, %{slots | held: Map.put(slots.held, slot, Stacks.present(stack))}}
end
