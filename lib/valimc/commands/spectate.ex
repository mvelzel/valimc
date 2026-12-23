defmodule Valimc.Commands.Spectate do
  @moduledoc """
  `/spectate [<target> [<player>]]` (`SpectateCommand`, VMC-053q6): a spectator
  looks through another entity, or through its own eyes again
  (`Valimc.Player.Camera`).
  """
  alias Valimc.Commands.{Feedback, Remote, Source, Targets}
  alias Valimc.Data.EntityTypes
  alias Valimc.Text
  alias Valimc.Text.{Error, Render}

  def spectate(arguments, source) do
    target =
      with %{"target" => selector} <- arguments,
           do: Targets.single_any(source, selector),
           else: (_ -> nil)

    player =
      case arguments do
        %{"player" => selector} -> Targets.single_player(source, selector)
        _ -> Source.player!(source)
      end

    if target && target.uuid == player.uuid, do: Error.fail!("commands.spectate.self")

    # Whether it is a spectator comes first; its session has the last word.
    unless spectator?(player), do: refuse!("not_spectator", player)

    if target && EntityTypes.tracking_range(type(target)) == 0,
      do: refuse!("cannot_spectate", target)

    case Remote.run!(player, {:spectate, target && camera(target)}) do
      true -> :ok
      false -> refuse!("not_spectator", player)
      _gone -> Error.fail!("argument.entity.notfound.player")
    end

    message =
      if target,
        do: Text.translatable("commands.spectate.success.started", [Source.display_name(target)]),
        else: Text.translatable("commands.spectate.success.stopped")

    Feedback.success(source, message, false)
    1
  end

  defp camera(target),
    do: Map.take(target, [:uuid, :entity_id, :dimension, :x, :y, :z, :pid, :section])

  defp type(%{type: type}), do: type
  defp type(_player), do: "minecraft:player"

  defp spectator?(player), do: player.game_mode.current == :spectator

  defp refuse!(key, entity),
    do:
      Error.fail!("commands.spectate.#{key}", [entity |> Source.display_name() |> Render.string()])
end
