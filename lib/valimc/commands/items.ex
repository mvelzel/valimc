defmodule Valimc.Commands.Items do
  @moduledoc """
  `/item` (`ItemCommands`, VMC-085, VMC-053q5): `replace` puts items into the slots
  of blocks and entities in order, `fill` over and over until all are full,
  `override` empties the rest. They come from an item or from the slots of other
  blocks and entities. `/item modify` and `… from … <modifier>` need item
  modifiers, which ValiMC does not run.
  """
  alias Valimc.Commands.{Feedback, Slots, Source}
  alias Valimc.Protocol.{ItemData, ItemTypes}
  alias Valimc.Text
  alias Valimc.Text.Error

  @modes %{"replace" => :once, "fill" => :cycle, "override" => :clear}

  @doc "The vanilla paths ValiMC does not run."
  def except do
    kinds = ~w(entity block)

    for(target <- kinds, do: ["item", "modify", target, "target", "slots", "modifier"]) ++
      for mode <- Map.keys(@modes),
          target <- kinds,
          from <- kinds,
          do:
            ["item", mode, target, "target", "slots", "from", from, "source"] ++
              ~w(sourceSlots modifier)
  end

  @doc "`/item replace|fill|override entity|block <target> <slots> with <item> [<count>]|from …`."
  def item(%{literals: [mode, kind | from]} = arguments, source) do
    target = Slots.at(kind, arguments["target"], source)
    {name, slots} = arguments["slots"]
    {stacks, known} = stacks(from, arguments, source)

    tracked = Slots.run(target, {:put, slots, stacks, @modes[mode]})
    selected = Enum.sum(for {_, {selected, _}} <- tracked, do: selected)
    if selected == 0, do: Error.fail!("commands.item.target.no_such_slot", [name])

    answer(
      source,
      target,
      for({at, {_, changed}} <- tracked, changed > 0, do: {at, changed}),
      known
    )
  end

  defp stacks(["with"], %{"item" => input} = arguments, _source) do
    stack = Slots.stack!(input, Map.get(arguments, "count", 1))
    {[stack], [stack]}
  end

  defp stacks(["from", kind], arguments, source) do
    {name, slots} = arguments["sourceSlots"]

    case kind |> Slots.at(arguments["source"], source) |> Slots.read(slots) do
      [] -> Error.fail!("commands.item.source.no_such_slot", [name])
      stacks -> {stacks, []}
    end
  end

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
    total = Enum.sum(for {_, n} <- changed, do: n)
    item = Enum.map(item, &Slots.display_name/1)

    {key, names} =
      case {target, changed} do
        {{:block, _, {x, y, z}}, _} ->
          {"block.replace.success", [total, x, y, z]}

        {_, [{entity, _}]} ->
          {"entity.replace.success.single", [total, Source.display_name(renamed(entity))]}

        {_, many} ->
          {"entity.replace.success.multiple", [length(many)]}
      end

    known = if item == [], do: "", else: ".known_item"
    Feedback.success(source, Text.translatable("commands.item.#{key}#{known}", names ++ item))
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
