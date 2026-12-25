defmodule Valimc.Commands.SlotWork do
  @moduledoc """
  A command's work on the slots a slot source names (VMC-053r4a, `ItemCommands`,
  `Valimc.Commands.LootData.SlotSources`): those of a target, the source's
  `container`, and of the entity that runs the command, its `this`.

  The slots are read from their owners, worked on here, and put back where they still
  hold what was read; else they are read again, with the random and the counts as they
  were before.
  """
  alias Valimc.Commands.{LootData, Slots, Source}
  alias Valimc.Commands.LootData.{Draws, SlotSources, Stacks}
  alias Valimc.Data.JavaRandom
  alias Valimc.Text.Error
  alias Valimc.World.Maps.Explorer

  # How often a command begins again on slots that change under it.
  @tries 10

  @doc "The slot source of a `minecraft:slot_source` argument's second part."
  def source(numbers) when is_list(numbers), do: {:range, "container", numbers}
  def source(source), do: source

  @doc "What a command's loot data is asked of: where it runs and what runs it."
  def context(source) do
    entity = Source.entity(source)

    %{
      origin: source.position,
      dimension: source.dimension,
      entities: if(entity, do: %{"this" => entity}, else: %{}),
      structures: []
    }
  end

  @doc """
  What `fun` gives as loot data is evaluated for a command, with a random of its own
  or at `random`: `{result, random}`. What cannot be is the command's error.
  """
  def evaluate(random \\ {:legacy, JavaRandom.create()}, fun) do
    case LootData.evaluate(random, fun) do
      {:ok, result, random} -> {result, random}
      {:error, reason} -> refuse!(reason)
    end
  end

  @doc "The error of a command whose loot data cannot be evaluated."
  def refuse!(reason), do: Error.refuse!("This loot data cannot be used: #{reason}")

  @doc """
  `fun.(context)`, again with each structure that an exploration map in it is of, from
  the same random.
  """
  def charted(context, fun) do
    random = Draws.outside(&{&1, &1})

    try do
      fun.(context)
    catch
      {:locate, tag, radius, skip} ->
        found =
          with %{origin: origin, dimension: dimension} when origin != nil <- context,
               {:ok, found} <- Explorer.find(dimension, tag, origin, radius, skip),
               do: found,
               else: (_ -> nil)

        Draws.outside(fn _ -> {nil, random} end)
        charted(Map.update(context, :structures, [{tag, found}], &[{tag, found} | &1]), fun)
    end
  end

  @doc "The items in the slots of all targets of `access`, an empty one as air."
  def items(slots, access, source) do
    for {_, access} <- targets(access),
        {tree, held} = slots(slots, access, source, "source"),
        item <- SlotSources.items(tree, held),
        do: item
  end

  @doc """
  Works on the slots of each target of `access` in turn: `work.(tree, state)` gives how
  many slots it set and the state after. `{selected, [{target, set}]}`.
  """
  def change(slots, access, source, work) do
    {changed, state} =
      Enum.map_reduce(targets(access), SlotSources.state(%{}), fn {target, access}, state ->
        {count, state} = change(slots, access, source, work, state, @tries)
        {{target, count}, state}
      end)

    {SlotSources.selected(state), changed}
  end

  defp change(_slots, _access, _source, _work, _state, 0),
    do: Error.refuse!("These slots change too often to be worked on")

  defp change(slots, access, source, work, before, tries) do
    random = Draws.outside(&{&1, &1})
    {tree, held} = slots(slots, access, source, "target")
    {count, state} = work.(tree, SlotSources.next(before, held))

    case put(state, held, access, source) do
      :stale ->
        Draws.outside(fn _ -> {nil, random} end)
        change(slots, access, source, work, before, tries - 1)

      refused ->
        {count - Enum.count(state.set, &(&1 in refused)), state}
    end
  end

  # The slots that did not take what they were to hold, or `:stale`.
  defp put(state, held, access, source) do
    changes =
      for {{holder, number} = slot, stack} <- state.held,
          slot in state.set or stack != held[slot] do
        {holder, {number, held[slot], stack}}
      end

    changes
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.reduce_while([], fn {holder, changes}, refused ->
      changes = chart(changes, source)

      case Slots.run(holder(holder, access, source), {:exchange, changes}) do
        [{_, taken}] when is_list(taken) ->
          {:cont, for({n, _, _} <- changes, n not in taken, do: {holder, n}) ++ refused}

        [{_, :stale}] ->
          {:halt, :stale}

        # Gone meanwhile.
        [] ->
          {:cont, for({n, _, _} <- changes, do: {holder, n}) ++ refused}
      end
    end)
  end

  # A map made here gets its own only as it is put somewhere.
  defp chart(changes, source) do
    stacks = for {_, _, stack} <- changes, stack != nil, do: stack
    charted = Explorer.chart(stacks, source.dimension)

    {changes, []} =
      Enum.map_reduce(changes, charted, fn
        {_, _, nil} = change, charted -> {change, charted}
        {number, was, _}, [stack | charted] -> {{number, was, Stacks.present(stack)}, charted}
      end)

    changes
  end

  defp targets({:block, _, position} = access), do: [{position, access}]
  defp targets({:entity, targets}), do: for(target <- targets, do: {target, {:entity, [target]}})

  defp slots(slots, access, source, side) do
    there = if Source.entity(source), do: ["container", "this"], else: ["container"]
    tree = slots |> source() |> SlotSources.slots(there)

    held =
      for {name, numbers} <- SlotSources.held(tree),
          holder = holder(name, access, source),
          {number, stack} <- Slots.held(holder, numbers, "commands.item.#{side}.not_a_container"),
          into: %{},
          do: {{name, number}, stack}

    {tree, held}
  end

  defp holder("container", access, _source), do: access
  defp holder("this", _access, source), do: {:entity, [Source.entity(source)]}
end
