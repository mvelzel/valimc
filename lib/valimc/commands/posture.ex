defmodule Valimc.Commands.Posture do
  @moduledoc """
  `/rotate` (`RotateCommand`) and `/swing` (`SwingCommand`), VMC-053q4: how a
  player or a body stands and moves its arm, asked of the session or the
  section it is in.
  """
  alias Valimc.Commands.{EntityData, Feedback, Remote, Source, Targets}
  alias Valimc.Commands.Parser.Coordinates
  alias Valimc.Data.EntityTypes
  alias Valimc.Text
  alias Valimc.Text.Error
  alias Valimc.World.Region

  # `SwingAnimation.DEFAULT`.
  @default {:whack, 6}

  def rotate(%{"target" => target} = arguments, source) do
    target = Targets.single_any(source, target)
    turned = turned(arguments, source, target)

    done =
      if body?(target) do
        {yaw, pitch} = turned.rotation
        EntityData.owned(target.section, &Region.move_entity(&1, target.uuid, nil, {yaw, pitch}))
      else
        Remote.run!(target, {:rotate, turned})
      end

    unless done == :ok, do: Error.fail!("argument.entity.notfound.entity")
    name = Source.display_name(target)
    Feedback.success(source, Text.translatable("commands.rotate.success", [name]))
    1
  end

  # A relative part turns by what it adds, which the client adds too.
  defp turned(%{"rotation" => coordinates}, source, target) do
    {yaw, pitch} = Coordinates.rotation_of(coordinates, source.rotation)
    {relative_pitch, relative_yaw} = Coordinates.relative_rotation(coordinates)
    yaw = if relative_yaw, do: yaw - target.yaw, else: yaw
    pitch = if relative_pitch, do: pitch - target.pitch, else: pitch

    %{
      rotation:
        {if(relative_yaw, do: target.yaw + yaw, else: yaw),
         clamp(if(relative_pitch, do: target.pitch + pitch, else: pitch))},
      shown: {:rotation, yaw, relative_yaw, pitch, relative_pitch}
    }
  end

  defp turned(arguments, source, target) do
    from = Source.anchored({target.x, target.y, target.z}, target, source.anchor)

    {to, at} =
      case arguments do
        %{"facingEntity" => selector} ->
          entity = Targets.single_any(source, selector)
          anchor = Map.get(arguments, "facingAnchor", :feet)

          {Source.anchored({entity.x, entity.y, entity.z}, entity, anchor),
           {entity.entity_id, anchor}}

        %{"facingLocation" => location} ->
          {Source.position(source, location), nil}
      end

    %{rotation: Source.facing(from, to), shown: {:look_at, source.anchor, to, at}}
  end

  defp clamp(pitch), do: pitch |> max(-90.0) |> min(90.0)

  @doc "`/swing [<targets> [mainhand|offhand [<animation> [<duration>]]]]`."
  def swing(%{literals: literals} = arguments, source) do
    targets =
      case arguments do
        %{"targets" => selector} -> Targets.required_any(source, selector)
        _ -> [Source.entity!(source)]
      end

    hand = if literals == ["offhand"], do: :off_hand, else: :main_hand
    {animation, duration} = @default
    animation = Map.get(arguments, "animation", animation)
    swing = {:swing, hand, animation, Map.get(arguments, "duration", duration)}
    living = Enum.filter(targets, &(not body?(&1) or EntityTypes.living?(&1.type)))
    {bodies, players} = Enum.split_with(living, &body?/1)

    for body <- bodies,
        do: EntityData.owned(body.section, &Region.entity_event(&1, body.uuid, swing))

    Remote.run_all(players, fn _ -> swing end)

    if living == [], do: Error.fail!("commands.swing.failed.notliving")
    Feedback.targets(source, living, "commands.swing.success")
    length(living)
  end

  defp body?(target), do: match?(%{kind: :body}, target)
end
