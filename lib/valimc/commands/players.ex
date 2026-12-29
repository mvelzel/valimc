defmodule Valimc.Commands.Players do
  @moduledoc """
  Player commands (VMC-053b): `gamemode`, `defaultgamemode`, `teleport`/`tp`,
  `give`, `clear`, `effect`, `experience`/`xp` and `kill`, after vanilla's command
  classes. Each target applies its change in its own connection, all at once
  (`Valimc.Commands.Remote`); messages follow `CommandResponseTracker`.
  """
  alias Valimc.Commands.Parser.Coordinates
  alias Valimc.Text.Error
  alias Valimc.Commands.{Entities, Feedback, Names, Source, Targets}
  alias Valimc.Text
  alias Valimc.Commands.Remote
  alias Valimc.Player.CommandOps
  alias Valimc.Data.EffectTypes
  alias Valimc.Protocol.ItemStack

  # ---- tracker ----

  # Vanilla's `CommandResponseTracker.sendFeedback` over `{target, value}` pairs:
  # "single" when exactly one target had a non-zero value; the result is the sum.
  defp respond(source, tracked, broadcast, messages) do
    nonzero = Enum.reject(tracked, fn {_target, value} -> value == 0 end)
    total = tracked |> Enum.map(&elem(&1, 1)) |> Enum.sum()
    if messages[:zero] && nonzero == [], do: Error.throw!(messages[:zero])

    message =
      case nonzero do
        [{target, _}] -> call(messages[:single], target, total)
        _ -> call(messages[:multiple], length(nonzero), total)
      end

    Feedback.success(source, message, broadcast)
    total
  end

  defp call(fun, subject, _total) when is_function(fun, 1), do: fun.(subject)
  defp call(fun, subject, total), do: fun.(subject, total)

  # Targets that did not answer are not counted (`:unavailable`).
  defp on_targets(targets, op_fun) do
    targets
    |> Remote.run_all!(op_fun)
    |> Enum.reject(&(elem(&1, 1) == :unavailable))
  end

  defp name(target), do: Source.display_name(target)

  # ---- gamemode ----

  @doc "`/gamemode <gamemode> [<target>]` (`GameModeCommand`)."
  def gamemode(%{"gamemode" => mode} = arguments, source) do
    targets =
      case arguments do
        %{"target" => selector} -> Targets.required_players(source, selector)
        _ -> [Source.player!(source)]
      end

    mode_name = Names.game_mode(mode)

    changed =
      for {target, :changed} <-
            on_targets(targets, fn target ->
              notice =
                if not Source.self?(source, target) and
                     Valimc.World.GameRules.get(:send_command_feedback),
                   do: Text.encode(Text.translatable("gameMode.changed", [mode_name]))

              {:game_mode, mode, notice}
            end) do
        message =
          if Source.self?(source, target),
            do: Text.translatable("commands.gamemode.success.self", [mode_name]),
            else: Text.translatable("commands.gamemode.success.other", [name(target), mode_name])

        Feedback.success(source, message)
      end

    length(changed)
  end

  @doc "`/defaultgamemode <gamemode>`: new players' mode, everyone's with `force-gamemode`."
  def default_gamemode(%{"gamemode" => mode}, source) do
    with {:error, reason} <- Valimc.World.Settings.put(default_game_mode: mode),
         do: Error.refuse!("The default game mode could not be saved (#{inspect(reason)})")

    Feedback.success(
      source,
      Text.translatable("commands.defaultgamemode.success", [Names.game_mode(mode)])
    )

    # `enforceGameTypeForPlayers`.
    if Valimc.config(:force_game_mode) do
      Valimc.Player.PlayerList.all()
      |> on_targets(fn _target -> {:game_mode, mode, nil} end)
      |> Enum.count(&(elem(&1, 1) == :changed))
    else
      0
    end
  end

  # ---- teleport ----

  @doc "`/teleport` and `/tp` (`TeleportCommand`)."
  def teleport(arguments, source) do
    targets =
      case arguments do
        %{"targets" => selector} -> Targets.required_any(source, selector)
        _ -> [Source.player!(source)]
      end

    case arguments do
      %{"destination" => selector} ->
        destination = Targets.single_any(source, selector)

        # Into the destination's dimension, as vanilla's `teleportTo` level (VMC-026b).
        pose = %{
          x: destination.x,
          y: destination.y,
          z: destination.z,
          yaw: wrap(destination.yaw),
          pitch: wrap(destination.pitch),
          dimension: Map.get(destination, :dimension, :overworld),
          relative: %{axes: {false, false, false}, turns: {false, false}}
        }

        tracked = move(targets, fn _ -> pose end)

        total =
          respond(source, Enum.map(tracked, &{elem(&1, 0), 1}), true,
            single:
              &Text.translatable("commands.teleport.success.entity.single", [
                name(&1),
                name(destination)
              ]),
            multiple: fn count, _ ->
              Text.translatable("commands.teleport.success.entity.multiple", [
                count,
                name(destination)
              ])
            end
          )

        total

      %{"location" => location} ->
        {x, y, z} = Source.position(source, location)

        rotation =
          arguments["rotation"] && Coordinates.rotation_of(arguments["rotation"], source.rotation)

        unless spawnable?({x, y, z}), do: Error.fail!("commands.teleport.invalidPosition")
        facing = facing(arguments, source)

        tracked =
          move(targets, fn target ->
            {yaw, pitch} =
              case rotation do
                nil ->
                  {target.yaw, target.pitch}

                {yaw, pitch} ->
                  {rotate(arguments["rotation"], 1, target.yaw, yaw),
                   rotate(arguments["rotation"], 0, target.pitch, pitch)}
              end

            # A location is in the source's dimension.
            pose = %{
              x: x,
              y: y,
              z: z,
              yaw: yaw,
              pitch: clamp_pitch(pitch),
              dimension: source.dimension,
              relative: %{
                axes: Coordinates.relative(location),
                turns: turns(arguments["rotation"])
              }
            }

            if facing, do: look_at(pose, facing, source, target), else: pose
          end)

        coordinates = Enum.map([x, y, z], &Valimc.Text.Number.fixed(&1 * 1.0, 6))

        total =
          respond(source, Enum.map(tracked, &{elem(&1, 0), 1}), true,
            single:
              &Text.translatable("commands.teleport.success.location.single", [
                name(&1) | coordinates
              ]),
            multiple: fn count, _ ->
              Text.translatable("commands.teleport.success.location.multiple", [
                count | coordinates
              ])
            end
          )

        total
    end
  end

  # The yaw's and the pitch's `~` (`getRelatives`); both without a rotation.
  defp turns(nil), do: {true, true}

  defp turns(rotation) do
    {pitch, yaw} = Coordinates.relative_rotation(rotation)
    {yaw, pitch}
  end

  # Players teleport in their own connections, bodies through their owners.
  defp move(targets, pose_of) do
    {bodies, players} = Enum.split_with(targets, &Entities.body?/1)
    on_targets(players, &{:teleport, pose_of.(&1)}) ++ Entities.teleport(bodies, pose_of)
  end

  # Where a target then looks: the place, and the entity if it is one's.
  defp facing(%{"facingLocation" => location}, source),
    do: {Source.position(source, location), nil}

  defp facing(%{"facingEntity" => selector} = arguments, source) do
    entity = Targets.single_any(source, selector)
    anchor = Map.get(arguments, "facingAnchor", :feet)

    {Source.anchored({entity.x, entity.y, entity.z}, entity, anchor), {entity.entity_id, anchor}}
  end

  defp facing(_arguments, _source), do: nil

  # `Entity.lookAt` of `target` from where it goes, by the source's anchor.
  defp look_at(pose, {to, at}, source, target) do
    from = Source.anchored({pose.x, pose.y, pose.z}, target, source.anchor)
    {yaw, pitch} = Source.facing(from, to)
    rotation = {yaw, clamp_pitch(pitch)}
    Map.put(pose, :look, %{rotation: rotation, shown: {:look_at, source.anchor, to, at}})
  end

  # A relative rotation component turns the target by the wrapped delta.
  defp rotate({:world, components}, index, current, value) do
    if elem(Enum.at(components, index), 0),
      do: current + wrap(value - current),
      else: wrap(value)
  end

  defp clamp_pitch(pitch), do: pitch |> max(-90.0) |> min(90.0)

  def spawnable?({x, y, z}) do
    {bx, by, bz} = {floor(x), floor(y), floor(z)}

    by >= -20_000_000 and by < 20_000_000 and bx >= -30_000_000 and bx < 30_000_000 and
      bz >= -30_000_000 and bz < 30_000_000
  end

  # ---- spawnpoint ----

  @doc "`/spawnpoint [<targets> [<pos> [<rotation>]]]` (`SetSpawnCommand`, VMC-053q4)."
  def spawnpoint(arguments, source) do
    targets =
      case arguments do
        %{"targets" => selector} -> Targets.required_players(source, selector)
        _ -> [Source.player!(source)]
      end

    {x, y, z} =
      position =
      case arguments do
        %{"pos" => pos} -> Source.block_pos(source, pos)
        _ -> source.position |> Tuple.to_list() |> Enum.map(&floor/1) |> List.to_tuple()
      end

    if is_map_key(arguments, "pos") and not spawnable?(position),
      do: Error.fail!("argument.pos.outofbounds")

    {yaw, pitch} =
      case arguments do
        %{"rotation" => rotation} -> Coordinates.rotation_of(rotation, source.rotation)
        _ -> {0.0, 0.0}
      end

    {yaw, pitch} = {wrap(yaw), clamp_pitch(pitch * 1.0)}

    point = %{
      dimension: source.dimension,
      position: position,
      yaw: yaw,
      pitch: pitch,
      forced: true
    }

    tracked = on_targets(targets, fn _ -> {:respawn_point, point} end)
    dimension = Valimc.World.Dimension.name(source.dimension)

    Feedback.targets(
      source,
      Enum.map(tracked, &elem(&1, 0)),
      "commands.spawnpoint.success",
      [x, y, z, {:float, yaw}, {:float, pitch}, dimension]
    )

    length(tracked)
  end

  # ---- give ----

  @doc "`/give <targets> <item> [<count>]` (`GiveCommand`)."
  def give(%{"targets" => selector, "item" => item} = arguments, source) do
    count = Map.get(arguments, "count", 1)
    stack = %{ItemStack.new(item.item, 1) | components: item.components, removed: item.removed}
    limit = ItemStack.max_stack_size(stack) * 100
    display = Valimc.Protocol.ItemData.display_name(stack)

    if count > limit,
      do: Error.fail!("commands.give.failed.toomanyitems", [limit, display])

    targets = Targets.required_players(source, selector)
    tracked = on_targets(targets, fn _ -> {:give, stack, count} end)

    respond(source, Enum.map(tracked, &{elem(&1, 0), 1}), true,
      single: &Text.translatable("commands.give.success.single", [count, display, name(&1)]),
      multiple: fn players, _ ->
        Text.translatable("commands.give.success.multiple", [count, display, players])
      end
    )

    length(targets)
  end

  # ---- clear ----

  @doc "`/clear [<targets> [<item> [<maxCount>]]]` (`ClearInventoryCommands`)."
  def clear(arguments, source) do
    targets =
      case arguments do
        %{"targets" => selector} -> Targets.required_players(source, selector)
        _ -> [Source.player!(source)]
      end

    predicate = Map.get(arguments, "item", {:all, []})
    max_count = Map.get(arguments, "maxCount", -1)

    tracked =
      on_targets(targets, fn _ ->
        {:clear, &Valimc.Commands.Parser.ItemPredicate.matches?(predicate, &1), max_count}
      end)

    tracked = Enum.map(tracked, fn {target, n} -> {target, if(is_integer(n), do: n, else: 0)} end)

    if Enum.all?(tracked, &(elem(&1, 1) == 0)) do
      case targets do
        [target] -> Error.fail!("clear.failed.single", [name(target)])
        _ -> Error.fail!("clear.failed.multiple", [length(targets)])
      end
    end

    kind = if max_count == 0, do: "test", else: "success"

    total =
      respond(source, tracked, true,
        single: fn target, total ->
          Text.translatable("commands.clear.#{kind}.single", [total, name(target)])
        end,
        multiple: fn players, total ->
          Text.translatable("commands.clear.#{kind}.multiple", [total, players])
        end
      )

    total
  end

  # ---- effect ----

  @doc "`/effect give <targets> <effect> [<seconds>|infinite …]` and `/effect clear` (`EffectCommands`)."
  def effect(%{literals: ["clear"]} = arguments, source), do: effect_clear(arguments, source)
  def effect(%{literals: ["give" | _]} = arguments, source), do: effect_give(arguments, source)

  defp effect_give(%{"targets" => selector, "effect" => asked} = arguments, source) do
    effects = effects(asked)
    amplifier = Map.get(arguments, "amplifier", 0)
    hide = Map.get(arguments, "hideParticles", false)
    targets = Targets.required_any(source, selector)
    if effects == [], do: Error.fail!("commands.effect.no_effects")

    tracked =
      each_effect(targets, effects, fn id ->
        {:ok, incoming} = CommandOps.rung(effect_ticks(id, arguments), amplifier, hide)
        {{:effect, id, incoming}, {:add, id, incoming}}
      end)

    respond(source, tracked, true,
      zero: failed("commands.effect.give.failed", tracked, [length(effects)]),
      single: &Text.translatable("commands.effect.give.success.single", [&2, name(&1)]),
      multiple: &Text.translatable("commands.effect.give.success.multiple", [&2, &1])
    )
  end

  # An instantaneous effect's duration is in ticks, one by default.
  defp effect_ticks(id, arguments) do
    instant = Valimc.Living.Effects.instantaneous?(id)

    case arguments do
      %{"seconds" => ticks} when instant -> ticks
      %{"seconds" => seconds} -> seconds * 20
      %{literals: ["give", "infinite" | _]} -> -1
      _ when instant -> 1
      _ -> 600
    end
  end

  # `/effect clear [<targets> [<effect>]]`.
  defp effect_clear(%{"targets" => selector, "effect" => asked}, source) do
    effects = effects(asked)
    targets = Targets.required_any(source, selector)
    if effects == [], do: Error.fail!("commands.effect.no_effects")
    tracked = each_effect(targets, effects, &{{:effect, &1, :remove}, {:remove, &1}})

    respond(source, tracked, true,
      zero: failed("commands.effect.clear.specific.failed", tracked, []),
      single: &Text.translatable("commands.effect.clear.specific.success.single", [&2, name(&1)]),
      multiple: &Text.translatable("commands.effect.clear.specific.success.multiple", [&2, &1])
    )
  end

  defp effect_clear(arguments, source) do
    targets =
      case arguments do
        %{"targets" => selector} -> Targets.required_any(source, selector)
        _ -> [Source.player!(source)]
      end

    tracked =
      for {target, reply} <- effect_targets(targets, :clear_effects, :clear),
          do: {target, value(reply)}

    respond(source, tracked, true,
      zero: Error.new("commands.effect.clear.everything.failed"),
      single: &Text.translatable("commands.effect.clear.everything.success.single", [name(&1)]),
      multiple: fn count, _ ->
        Text.translatable("commands.effect.clear.everything.success.multiple", [count])
      end
    )
  end

  # The ids of the effect or of the tag's effects.
  defp effects({:resource, effect}), do: [EffectTypes.id(effect)]
  defp effects({:tag, _tag, ids}), do: ids

  # `[{target, how many of the effects changed it}]`.
  defp each_effect(targets, effects, operation) do
    effects
    |> Enum.map(fn id ->
      {session, section} = operation.(id)
      effect_targets(targets, session, section)
    end)
    |> Enum.zip_with(fn [{target, _} | _] = replies ->
      {target, Enum.count(replies, &(elem(&1, 1) == true))}
    end)
  end

  # Of all targets, as none changed (`ElementType.ANY`).
  defp failed(key, [{target, _}], arguments),
    do: Error.new(key <> ".single", arguments ++ [name(target)])

  defp failed(key, tracked, arguments),
    do: Error.new(key <> ".multiple", arguments ++ [length(tracked)])

  defp value(true), do: 1
  defp value(_), do: 0

  # Players take the operation in their sessions, mobs in their sections.
  defp effect_targets(targets, operation, action) do
    {bodies, players} = Enum.split_with(targets, &Entities.body?/1)
    on_targets(players, fn _ -> operation end) ++ Entities.effect(bodies, action)
  end

  # ---- experience ----

  @doc "`/experience add|set <targets> <amount> [points|levels]` and `query`."
  def experience(%{literals: [operation | kind]} = arguments, source) do
    kind = if kind == ["levels"], do: :levels, else: :points
    operation = String.to_existing_atom(operation)

    case arguments do
      %{"target" => selector} when operation == :query ->
        target = Targets.single_player(source, selector)
        value = Remote.run!(target, {:experience, {:query, kind}})
        value = if is_integer(value), do: value, else: 0

        Feedback.success(
          source,
          Text.translatable("commands.experience.query.#{kind}", [name(target), value]),
          false
        )

        value

      %{"target" => selector, "amount" => amount} ->
        targets = Targets.required_players(source, selector)

        tracked = on_targets(targets, fn _ -> {:experience, {operation, amount, kind}} end)

        tracked =
          Enum.map(tracked, fn {target, reply} ->
            {target, if(reply in [:ok, true], do: 1, else: 0)}
          end)

        zero =
          if operation == :set and kind == :points,
            do: Error.new("commands.experience.set.points.invalid")

        total =
          respond(source, tracked, true,
            zero: zero,
            single:
              &Text.translatable("commands.experience.#{operation}.#{kind}.success.single", [
                amount,
                name(&1)
              ]),
            multiple: fn count, _ ->
              Text.translatable("commands.experience.#{operation}.#{kind}.success.multiple", [
                amount,
                count
              ])
            end
          )

        total
    end
  end

  # ---- kill ----

  @doc """
  `/kill [<targets>]` (`KillCommand`): players die by `genericKill`, as do
  mobs; other entities are removed (VMC-043a).
  """
  def kill(arguments, source) do
    targets =
      case arguments do
        %{"targets" => selector} -> Targets.required_any(source, selector)
        _ -> [Source.entity!(source)]
      end

    {bodies, players} = Enum.split_with(targets, &Entities.body?/1)
    tracked = on_targets(players, fn _ -> :kill end) ++ Entities.kill(bodies)

    total =
      respond(source, Enum.map(tracked, &{elem(&1, 0), 1}), true,
        single: &Text.translatable("commands.kill.success.single", [name(&1)]),
        multiple: fn count, _ -> Text.translatable("commands.kill.success.multiple", [count]) end
      )

    total
  end

  # `Mth.wrapDegrees` for floats.
  defp wrap(degrees) do
    degrees = :math.fmod(degrees * 1.0, 360.0)
    degrees = if degrees >= 180.0, do: degrees - 360.0, else: degrees
    if degrees < -180.0, do: degrees + 360.0, else: degrees
  end
end
