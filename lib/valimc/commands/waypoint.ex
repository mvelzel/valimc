defmodule Valimc.Commands.Waypoint do
  @moduledoc """
  `/waypoint` (`WaypointCommand`, VMC-097g): lists who is on the locator bar
  of the source's dimension, and changes the icon of a living entity, which its
  section or session keeps.
  """
  alias Valimc.Commands.{EntityData, Feedback, Remote, Targets}
  alias Valimc.Data.EntityTypes
  alias Valimc.Text
  alias Valimc.Text.{Codec, Error}
  alias Valimc.World.{Dimension, Region, Scoreboard, Waypoints}
  alias Valimc.World.Scoreboard.Names

  def waypoint(%{literals: ["list"]}, source) do
    dimension = Dimension.name(source.dimension)

    listed =
      for {{_, uuid}, _, {_, _, own}, _, _, _, _, _, _} <- Waypoints.rows(source.dimension),
          entity = Targets.by_id(source, uuid),
          do: listed(entity, own.color, dimension)

    case listed do
      [] ->
        say(source, "list.empty", [dimension])
        0

      names ->
        say(source, "list.success", [length(names), dimension, Text.join(names)])
        length(names)
    end
  end

  def waypoint(%{"waypoint" => selector, literals: ["modify" | words]} = arguments, source) do
    target = Targets.single_any(source, selector)

    unless player?(target) or EntityTypes.living?(target.type),
      do: Error.fail!("argument.waypoint.invalid")

    modify(words, arguments, source, target)
    0
  end

  defp modify(["color"], %{"color" => name}, source, target) do
    change!(target, {:color, Codec.rgb(name)})
    say(source, "modify.color", [name |> Text.literal() |> Text.color(name)])
  end

  defp modify(["color", "hex"], %{"color" => color}, source, target) do
    change!(target, {:color, color})
    hex = hex(color)
    say(source, "modify.color", [hex |> Text.literal() |> Text.color("#" <> hex)])
  end

  defp modify(["color", "reset"], _arguments, source, target) do
    change!(target, {:color, nil})
    say(source, "modify.color.reset", [])
  end

  defp modify(["style", "reset"], _arguments, source, target) do
    change!(target, {:style, nil})
    say(source, "modify.style", [])
  end

  defp modify(["style", "set"], %{"style" => style}, source, target) do
    change!(target, {:style, style})
    say(source, "modify.style", [])
  end

  defp change!(target, change) do
    answer =
      if player?(target),
        do: Remote.run!(target, {:waypoint_icon, change}),
        else: EntityData.owned(target.section, &Region.waypoint_icon(&1, target.uuid, change))

    unless match?({:ok, _}, answer), do: Error.fail!("argument.entity.notfound.entity")
  end

  # Its name in its own colour; a click asks for a teleport to it.
  defp listed(entity, color, dimension) do
    place = "#{floor(entity.x)} #{floor(entity.y)} #{floor(entity.z)}"
    holder = holder(entity)

    Names.feedback(holder, Scoreboard.team_of(holder.name))
    |> Text.style([
      {"click_event", Text.suggest_command("/execute in #{dimension} run tp @s #{place}")},
      {"hover_event", Text.show_text(Text.translatable("chat.coordinates.tooltip"))},
      {"color", "#" <> hex(color || 0xFFFFFF)}
    ])
  end

  defp holder(%{kind: :body} = body), do: Names.entity_holder(body.type, body.uuid, body.display)
  defp holder(player), do: Names.player_holder(player.name, player.uuid)

  defp hex(color),
    do: color |> Bitwise.band(0xFFFFFF) |> Integer.to_string(16) |> String.pad_leading(6, "0")

  defp say(source, key, arguments),
    do: Feedback.success(source, Text.translatable("commands.waypoint." <> key, arguments), false)

  defp player?(target), do: not match?(%{kind: :body}, target)
end
