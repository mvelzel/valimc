defmodule Valimc.Commands.Tag do
  @moduledoc "`/tag` (`TagCommand`, VMC-053q1): the scoreboard tags of entities."
  alias Valimc.Commands.{EntityData, Feedback, Source, Targets}
  alias Valimc.Text

  @doc "The tags a removed one may be of the selected entities (`getTags`)."
  def suggest(_path, %{"targets" => selector}, source),
    do: source |> Targets.entities(selector) |> tags()

  def suggest(_path, _arguments, _source), do: []

  def tag(%{"targets" => selector, literals: ["list"]}, source) do
    entities = Targets.required_any(source, selector)
    tags = tags(entities)
    count = length(tags)

    # `CommandResponseTracker`: only the entities with tags count, so without
    # any tag the message is of none.
    message =
      case Enum.reject(entities, &(Targets.tags(&1) == [])) do
        [] ->
          Text.translatable("commands.tag.list.multiple.empty", [0])

        [one] ->
          name = Source.display_name(one)
          Text.translatable("commands.tag.list.single.success", [name, count, listed(tags)])

        many ->
          counts = [length(many), count, listed(tags)]
          Text.translatable("commands.tag.list.multiple.success", counts)
      end

    Feedback.success(source, message, false)
    count
  end

  def tag(%{"targets" => selector, "name" => name, literals: [action]}, source) do
    entities = Targets.required_any(source, selector)

    changed =
      MapSet.new(EntityData.tag(entities, {String.to_existing_atom(action), name}), & &1.uuid)

    tracked = Enum.map(entities, &{&1, if(&1.uuid in changed, do: 1, else: 0)})

    Feedback.tracked(source, tracked, "commands.tag.#{action}.success",
      single: fn entity, _ -> [name, Source.display_name(entity)] end,
      multiple: &[name, &1],
      zero: "commands.tag.#{action}.failed"
    )
  end

  defp tags(entities),
    do: entities |> Enum.flat_map(&Targets.tags/1) |> Enum.uniq() |> Enum.sort()

  # `ComponentUtils.formatList`: green, a grey comma between.
  defp listed(tags), do: Text.join(Enum.map(tags, &Text.color(Text.literal(&1), "green")))
end
