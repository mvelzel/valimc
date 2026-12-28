defmodule Valimc.Commands.Items do
  @moduledoc """
  `/item` (`ItemCommands`, VMC-085, VMC-053q5, VMC-053r4a): `replace` puts items into the
  slots of blocks and entities in order, `fill` over and over until all are full,
  `override` empties the rest, and `modify` changes what is in them. Items come from an
  item or from the slots of other blocks and entities, there as a modifier makes them.
  """
  alias Valimc.Commands.{Feedback, Slots, SlotWork, Source}
  alias Valimc.Commands.LootData.{Modifiers, SlotSources, Stacks}
  alias Valimc.Protocol.{ItemData, ItemTypes}
  alias Valimc.Text
  alias Valimc.Text.Error
  alias Valimc.World.Maps.Explorer

  @modes %{"replace" => :once, "fill" => :cycle, "override" => :clear}
  # What comes after the last item, as a slot source is filled.
  @rest %{"replace" => :none, "fill" => :cycle, "override" => :air}

  @doc """
  `/item replace|fill|override entity|block <target> <slots> with <item> [<count>]|from …`
  and `/item modify entity|block <target> <slots> <modifier>`.
  """
  def item(%{literals: ["modify", kind]} = arguments, source), do: modify(kind, arguments, source)

  def item(%{literals: [mode, kind | from]} = arguments, source) do
    target = Slots.at(kind, arguments["target"], source)
    {name, slots} = arguments["slots"]
    {stacks, known} = stacks(from, arguments, source)
    # Only `override` has something to do without any.
    if stacks == [] and mode != "override",
      do: no_slot!("source", elem(arguments["sourceSlots"], 0))

    changed = put(slots, target, stacks, mode, name, source)
    answer(source, target, changed, known)
  end

  # A range's slots are filled by their owner in one go.
  defp put(slots, target, stacks, mode, name, _source) when is_list(slots) do
    tracked = Slots.run(target, {:put, slots, stacks, @modes[mode]})
    selected = Enum.sum(for {_, {selected, _}} <- tracked, do: selected)
    if selected == 0, do: no_slot!("target", name)
    for {at, {_, changed}} <- tracked, changed > 0, do: {at, changed}
  end

  defp put(slots, target, stacks, mode, name, source) do
    items = {Enum.map(stacks, &(&1 || Stacks.air())), @rest[mode]}
    changed(slots, target, name, source, &SlotSources.replace(&1, items, &2))
  end

  defp modify(kind, %{"modifier" => modifier} = arguments, source) do
    target = Slots.at(kind, arguments["target"], source)
    {name, slots} = arguments["slots"]
    change = modified(modifier, source)
    changed = changed(slots, target, name, source, &SlotSources.modify(&1, change, &2))
    if changed == [], do: Error.fail!("commands.item.target.failed")
    succeed(source, target, changed, "modify", "", [])
  end

  defp changed(slots, target, name, source, work) do
    {{selected, changed}, _random} =
      SlotWork.evaluate(fn -> SlotWork.change(slots, target, source, work) end)

    if selected == 0, do: no_slot!("target", name)
    Enum.filter(changed, fn {_, count} -> count > 0 end)
  end

  # `ItemCommands.applyModifier`
  defp modified(modifier, source) do
    context = SlotWork.context(source)

    fn stack ->
      context
      |> SlotWork.charted(&Modifiers.run(modifier, stack, &1))
      |> Stacks.limited()
      |> Stacks.finished()
    end
  end

  defp stacks(["with"], %{"item" => input} = arguments, _source) do
    stack = Slots.stack!(input, Map.get(arguments, "count", 1))
    {[stack], [stack]}
  end

  defp stacks(["from", kind], arguments, source) do
    {_, slots} = arguments["sourceSlots"]
    access = Slots.at(kind, arguments["source"], source)

    stacks =
      case arguments do
        %{"modifier" => modifier} ->
          change = modified(modifier, source)
          fun = fn -> slots |> SlotWork.items(access, source) |> Enum.map(change) end
          {stacks, _random} = SlotWork.evaluate(fun)
          stacks |> Enum.map(&Stacks.present/1) |> Explorer.chart(source.dimension)

        _ when is_list(slots) ->
          Slots.read(access, slots)

        _ ->
          {stacks, _random} =
            SlotWork.evaluate(fn -> SlotWork.items(slots, access, source) end)

          Enum.map(stacks, &Stacks.present/1)
      end

    {stacks, []}
  end

  defp no_slot!(side, nil), do: Error.fail!("commands.item.#{side}.no_such_slot.unnamed")
  defp no_slot!(side, name), do: Error.fail!("commands.item.#{side}.no_such_slot", [name])

  defp answer(_source, _target, [], []), do: Error.fail!("commands.item.target.failed")

  # The stack itself, which reads as `ItemStack.toString`.
  defp answer(_source, _target, [], [stack]) do
    text =
      if stack,
        do: "#{stack.count} #{ItemTypes.item(stack.item_id)["name"]}",
        else: "0 minecraft:air"

    Error.fail!("commands.item.target.failed.known_item", [text])
  end

  defp answer(source, target, changed, item) do
    known = if item == [], do: "", else: ".known_item"
    succeed(source, target, changed, "replace", known, Enum.map(item, &Slots.display_name/1))
  end

  defp succeed(source, target, changed, verb, suffix, item) do
    total = Enum.sum(for {_, n} <- changed, do: n)

    {key, names} =
      case {target, changed} do
        {{:block, _, {x, y, z}}, _} ->
          {"block.#{verb}.success", [total, x, y, z]}

        {_, [{entity, _}]} ->
          {"entity.#{verb}.success.single", [total, Source.display_name(renamed(entity))]}

        {_, many} ->
          {"entity.#{verb}.success.multiple", [length(many)]}
      end

    Feedback.success(source, Text.translatable("commands.item.#{key}#{suffix}", names ++ item))
    total
  end

  # An item goes by its new contents.
  defp renamed(%{kind: :body, type: "minecraft:item"} = entity) do
    case Slots.read({:entity, [entity]}, [0]) do
      [stack] when stack != nil -> %{entity | display: ItemData.item_name(stack)}
      _ -> %{entity | display: Text.translatable("block.minecraft.air")}
    end
  end

  defp renamed(entity), do: entity
end
