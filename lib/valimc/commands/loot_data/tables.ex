defmodule Valimc.Commands.LootData.Tables do
  @moduledoc """
  Loot tables (`LootTable`, `LootPool`, `LootPoolEntries`), all of vanilla's parts:
  `read/1` turns one into a term, `items/2` gives what it drops and `fill/3` how it
  lies in a container.

  Each stack goes on its own through the modifiers of its entry, its pool and its
  table before the next is made, as each may ask for random numbers; `out`
  is the function that takes it.
  """
  import Valimc.Protocol.DataFields
  alias Valimc.Commands.LootData

  alias Valimc.Commands.LootData.{Conditions, Draws, Modifiers, Numbers, SlotSources, Stacks}
  alias Valimc.Protocol.ItemPredicate, as: Items

  alias Valimc.Protocol.ItemStack

  @collected {__MODULE__, :collected}
  @int_min -2_147_483_648
  @int_max 2_147_483_647

  # ## Reading

  @doc "A loot table."
  def read(tag) do
    fields = fields!(tag)

    %{
      sequence: optional!(fields, "random_sequence", nil, &id!/1),
      pools: optional!(fields, "pools", [], &list!(&1, fn tag -> pool(tag) end)),
      modifier: optional!(fields, "modifier", nil, &Modifiers.read/1)
    }
  end

  defp pool(tag) do
    fields = fields!(tag)

    %{
      entries: required!(fields, "entries", &list!(&1, fn tag -> read_entry(tag) end)),
      condition: optional!(fields, "condition", nil, &Conditions.read/1),
      modifier: optional!(fields, "modifier", nil, &Modifiers.read/1),
      rolls: required!(fields, "rolls", &Numbers.read_int/1),
      bonus: optional!(fields, "bonus_rolls", 0.0, &Numbers.read_float/1)
    }
  end

  @doc "An entry of a pool: `{what, condition, modifier, {weight, quality}}`."
  def read_entry(tag) do
    {kind, fields} = typed!(tag)
    whole = &int!(&1, @int_min..@int_max)

    {entry(kind, fields), optional!(fields, "condition", nil, &Conditions.read/1),
     optional!(fields, "modifier", nil, &Modifiers.read/1),
     {optional!(fields, "weight", 1, whole), optional!(fields, "quality", 0, whole)}}
  end

  defp entry("empty", _fields), do: {:single, :empty}
  defp entry("item", fields), do: {:single, {:item, required!(fields, "name", &item!/1)}}
  defp entry("dynamic", fields), do: {:single, {:dynamic, required!(fields, "name", &id!/1)}}

  defp entry("slots", fields),
    do: {:single, {:slots, required!(fields, "slot_source", &SlotSources.read/1)}}

  defp entry("loot_table", fields),
    do: expandable(fields, "value", :table, &holders!(&1, :table, fn tag -> read(tag) end))

  defp entry("tag", fields), do: expandable(fields, "items", :item, &Items.items!/1)

  defp entry(kind, fields) when kind in ~w(alternatives sequence group),
    do:
      {:children, kind, required!(fields, "children", &list!(&1, fn tag -> read_entry(tag) end))}

  defp entry(kind, _fields), do: refuse!("there is no entry #{kind}")

  defp expandable(fields, key, kind, read),
    do: {:many, kind, required!(fields, key, read), optional!(fields, "expand", false, &flag!/1)}

  # ## Drawing

  @doc "What `table`, a table or `{:ref, :table, id}`, drops: stacks, nil for an empty one."
  def items(table, context),
    do:
      collect(fn out -> draw(table, splitter(out), context) end)
      |> Enum.map(&(&1 |> Stacks.finished() |> Stacks.present()))

  @doc "`LootTable.fill` of an empty container of `size` slots, as a tuple."
  def fill(table, size, context) do
    items = items(table, context)
    slots = 0..(size - 1)//1 |> Enum.to_list() |> Draws.shuffle()

    # The last slot first.
    held =
      items |> Enum.reject(&is_nil/1) |> split(length(slots)) |> Enum.zip(Enum.reverse(slots))

    at = Map.new(held, fn {stack, slot} -> {slot, stack} end)
    0..(size - 1)//1 |> Enum.map(&at[&1]) |> List.to_tuple()
  end

  # `shuffleAndSplitItems`
  defp split(items, slots) do
    {many, single} = Enum.split_with(items, &(&1.count > 1))
    many |> split_up(Enum.reverse(single), length(single), slots) |> Draws.shuffle()
  end

  defp split_up([_ | _] = many, done, count, slots) when slots - count - length(many) > 0 do
    {stack, many} = List.pop_at(many, Draws.between(0, length(many) - 1))
    taken = Draws.between(1, div(stack.count, 2))

    {many, done, count} =
      Enum.reduce([stack.count - taken, taken], {many, done, count}, fn n, {many, done, count} ->
        part = %{stack | count: n}

        if n > 1 and Draws.boolean(),
          do: {many ++ [part], done, count},
          else: {many, [part | done], count + 1}
      end)

    split_up(many, done, count, slots)
  end

  defp split_up(many, done, _count, _slots), do: Enum.reverse(done) ++ many

  @doc "The stacks that `fun` gives to the function it gets, in order."
  def collect(fun) do
    before = Process.put(@collected, [])

    try do
      fun.(&Process.put(@collected, [&1 | Process.get(@collected)]))
      Enum.reverse(Process.get(@collected))
    after
      Process.put(@collected, before)
    end
  end

  # `createStackSplitter`
  defp splitter(out) do
    fn stack ->
      most = ItemStack.max_stack_size(stack)

      if Stacks.empty?(stack) or stack.count < most,
        do: out.(stack),
        else: parts(stack, stack.count, most, out)
    end
  end

  defp parts(_stack, left, _most, _out) when left < 1, do: :ok

  defp parts(stack, left, most, out) do
    Draws.step()
    out.(%{stack | count: min(left, most)})
    parts(stack, left - most, most, out)
  end

  # `getRandomItemsRaw`: a table that comes to itself drops nothing there.
  defp draw(table, out, context) do
    above = Map.get(context, :tables, [])

    if table not in above do
      context = Map.put(context, :tables, [table | above])
      %{pools: pools, modifier: modifier} = own(table)
      out = modified(modifier, out, context)
      Enum.each(pools, &roll(&1, out, context))
    end
  end

  defp own({:ref, _, id}), do: LootData.fetch!(:table, id)
  defp own(table), do: table

  defp modified(nil, out, _context), do: out
  defp modified(modifier, out, context), do: &out.(Modifiers.run(modifier, &1, context))

  defp roll(pool, out, context) do
    if pool.condition == nil or Conditions.test?(pool.condition, context) do
      out = modified(pool.modifier, out, context)
      rolls = Numbers.int(pool.rolls, context)
      luck = Map.get(context, :luck, 0.0)
      add(rolls + floor(Numbers.float(pool.bonus, context) * luck), pool.entries, out, context)
    end
  end

  defp add(rolls, _entries, _out, _context) when rolls < 1, do: :ok

  defp add(rolls, entries, out, context) do
    Draws.step()

    expanded = collect(fn emit -> Enum.each(entries, &expand(&1, emit, context)) end)

    case Enum.filter(expanded, fn {weight, _} -> weight > 0 end) do
      [] ->
        :ok

      [{_, create}] ->
        create.(out, context)

      valid ->
        total = valid |> Enum.map(&elem(&1, 0)) |> Enum.sum()
        if total > @int_max, do: throw({:refused, "its weights are too large"})
        pick(valid, Draws.int(total)).(out, context)
    end

    add(rolls - 1, entries, out, context)
  end

  defp pick([{weight, create} | _], at) when at < weight, do: create
  defp pick([{weight, _} | rest], at), do: pick(rest, at - weight)

  @doc "Every one of the stacks of `entry`, whatever its weight (`set_contents`)."
  def create_all(entry, out, context),
    do: expand(entry, fn {_, create} -> create.(splitter(out), context) end, context)

  # `expand`: gives `{weight, create}` of each entry there is to `emit`, and whether this
  # one took part.
  defp expand({what, condition, modifier, weight}, emit, context) do
    Draws.step()

    if condition == nil or Conditions.test?(condition, context),
      do: expand_own(what, weight(weight, context), adjusted(modifier, emit), context),
      else: false
  end

  defp adjusted(nil, emit), do: emit

  defp adjusted(modifier, emit) do
    fn {weight, create} ->
      emit.({weight, fn out, context -> create.(modified(modifier, out, context), context) end})
    end
  end

  defp weight({weight, quality}, context),
    do: max(floor(weight + quality * Map.get(context, :luck, 0.0)), 0)

  defp expand_own({:single, what}, weight, emit, _context) do
    emit.({weight, creates([what])})
    true
  end

  defp expand_own({:many, kind, elements, expand}, weight, emit, _context) do
    all = for element <- LootData.elements(elements), do: {kind, element}

    if expand,
      do: Enum.each(all, &emit.({weight, creates([&1])})),
      else: emit.({weight, creates(all)})

    true
  end

  # The first child that takes part ends alternatives, the first that does not a
  # sequence; a group goes on.
  defp expand_own({:children, "alternatives", children}, _weight, emit, context),
    do: Enum.any?(children, &expand(&1, emit, context))

  defp expand_own({:children, "sequence", children}, _weight, emit, context),
    do: Enum.all?(children, &expand(&1, emit, context))

  defp expand_own({:children, "group", children}, _weight, emit, context) do
    Enum.each(children, &expand(&1, emit, context))
    true
  end

  defp creates(all), do: fn out, context -> Enum.each(all, &create(&1, out, context)) end

  defp create(:empty, _out, _context), do: :ok
  defp create({:item, name}, out, _context), do: out.(ItemStack.new(name, 1))
  defp create({:table, table}, out, context), do: draw(table, out, context)

  defp create({:dynamic, name}, out, context),
    do: context |> Map.get(:dynamic, %{}) |> Map.get(name, []) |> Enum.each(out)

  defp create({:slots, source}, out, context) do
    source
    |> SlotSources.of(context)
    |> Enum.reject(&Stacks.empty?/1)
    |> Enum.each(out)
  end
end
