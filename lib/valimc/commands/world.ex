defmodule Valimc.Commands.World do
  @moduledoc """
  World commands (VMC-053c) after vanilla's command classes: `time` on 26.3's
  world clocks, `weather`, `difficulty`, `gamerule` and the client's game rule
  screen (VMC-006d),
  `setblock`, `fill`, `setworldspawn` and `seed`. Clock, weather and
  difficulty changes go through the environment owner (`World.Clock`); block
  changes are box edits, all or nothing across region owners
  (`Valimc.World.BoxEdit`).
  """
  require Logger
  alias Valimc.Commands.Parser.BlockInput
  alias Valimc.Text.Error
  alias Valimc.Commands.{Facts, Feedback, Names, Source}
  alias Valimc.World.BoxEdit
  alias Valimc.Text
  alias Valimc.World.{Clock, GameRules}

  @int_max 2_147_483_647

  # ---- time ----

  defp clock_id(%{"clock" => clock}, _source), do: clock

  # The source dimension's default clock; the Nether has none (VMC-026b).
  defp clock_id(_, source) do
    facts = Valimc.World.Dimension.facts(source.dimension)
    facts.default_clock || Error.fail!("commands.time.no_default_clock", [facts.type])
  end

  defp clock(id), do: Map.fetch!(Clock.snapshot().clocks, id)

  defp configure!(operation) do
    case Clock.configure(operation) do
      :ok ->
        :ok

      {:error, reason} ->
        Error.throw!(%Error{
          message: Text.literal("The clock refused the change (#{inspect(reason)})")
        })
    end
  end

  defp wrap_long(value), do: rem(value, @int_max)

  @doc "`/time [of <clock>] set|add|pause|resume|rate|query …` on 26.3's world clocks."
  def time(%{literals: literals} = arguments, source) do
    case {List.delete(literals, "of"), arguments} do
      {["set"], %{"timemarker" => _}} -> time_set_marker(arguments, source)
      {["set"], _} -> time_set(arguments, source)
      {["add"], _} -> time_add(arguments, source)
      {["pause"], _} -> pause(arguments, source, true)
      {["resume"], _} -> pause(arguments, source, false)
      {["rate"], _} -> time_rate(arguments, source)
      {["query", "time"], _} -> time_query(arguments, source)
      {["query", "gametime"], _} -> time_query_gametime(source)
      {["query", "repetition"], _} -> time_query_timeline(arguments, source, true)
      {["query"], _} -> time_query_timeline(arguments, source, false)
    end
  end

  @doc "`/time` markers (suggested ones) and timelines of the clock in use."
  def suggest(path, arguments, source) do
    clock =
      arguments["clock"] || Valimc.World.Dimension.facts(source.dimension).default_clock ||
        "minecraft:overworld"

    case List.last(path) do
      "timemarker" ->
        {:resources,
         for({id, %{"clock" => ^clock, "suggested" => true}} <- Facts.time_markers(), do: id)}

      "timeline" ->
        {:resources, for({id, %{"clock" => ^clock}} <- Facts.timelines(), do: id)}

      _ ->
        {:resources, []}
    end
  end

  # `/time set <time>`.
  defp time_set(%{"time" => time} = arguments, source) do
    id = clock_id(arguments, source)

    if clock(id).total_ticks == time,
      do: Error.fail!("commands.time.set.already_at_time", [id, time])

    configure!({id, :ticks, time})
    Feedback.success(source, Text.translatable("commands.time.set.absolute", [id, time]))
    time
  end

  # `/time set <timemarker>`: forward to the marker's next occurrence.
  defp time_set_marker(%{"timemarker" => marker} = arguments, source) do
    id = clock_id(arguments, source)

    case Facts.time_markers()[marker] do
      %{"clock" => ^id, "ticks" => ticks} = facts ->
        total = clock(id).total_ticks
        period = facts["period"]

        at =
          if period, do: rem(total, period) == ticks, else: total == ticks

        if at, do: Error.fail!("commands.time.set.already_at_time_marker", [id, marker])

        next =
          if period do
            delta = ticks - rem(total, period)
            total + if(delta > 0, do: delta, else: period + delta)
          else
            ticks
          end

        configure!({id, :ticks, next})
        Feedback.success(source, Text.translatable("commands.time.set.time_marker", [id, marker]))
        wrap_long(next)

      _ ->
        Error.fail!("commands.time.no_time_marker_found", [marker, id])
    end
  end

  # `/time add <time>`.
  defp time_add(%{"time" => time} = arguments, source) do
    id = clock_id(arguments, source)
    total = max(clock(id).total_ticks + time, 0)
    configure!({id, :ticks, total})

    Feedback.success(
      source,
      Text.translatable("commands.time.set.absolute", [id, {:long, total}])
    )

    wrap_long(total)
  end

  defp pause(arguments, source, paused) do
    id = clock_id(arguments, source)

    if clock(id).paused == paused,
      do:
        Error.fail!(
          if(paused,
            do: "commands.time.pause.already_paused",
            else: "commands.time.pause.already_running"
          ),
          [id]
        )

    configure!({id, :paused, paused})

    Feedback.success(
      source,
      Text.translatable(if(paused, do: "commands.time.pause", else: "commands.time.resume"), [id])
    )

    1
  end

  # `/time rate <rate>`.
  defp time_rate(%{"rate" => rate} = arguments, source) do
    id = clock_id(arguments, source)

    if clock(id).rate == rate,
      do: Error.fail!("commands.time.rate.already_same", [id, {:float, rate}])

    configure!({id, :rate, rate})
    Feedback.success(source, Text.translatable("commands.time.rate", [id, {:float, rate}]))
    1
  end

  # `/time query time`.
  defp time_query(arguments, source) do
    id = clock_id(arguments, source)
    total = clock(id).total_ticks

    Feedback.success(
      source,
      Text.translatable("commands.time.query.absolute", [id, {:long, total}]),
      false
    )

    wrap_long(total)
  end

  # `/time query <timeline> [repetition]`.
  defp time_query_timeline(%{"timeline" => timeline} = arguments, source, repetition) do
    id = clock_id(arguments, source)
    facts = Facts.timelines()[timeline]

    if facts["clock"] != id,
      do: Error.fail!("commands.time.wrong_timeline_for_clock", [timeline, id])

    total = clock(id).total_ticks
    period = facts["period"]

    {key, value} =
      if repetition,
        do:
          {"commands.time.query.timeline.repetitions",
           if(period, do: div(total, period), else: 0)},
        else: {"commands.time.query.timeline", if(period, do: rem(total, period), else: total)}

    Feedback.success(source, Text.translatable(key, [timeline, {:long, value}]), false)
    wrap_long(value)
  end

  # `/time query gametime`.
  defp time_query_gametime(source) do
    game_time = Clock.snapshot().game_time

    Feedback.success(
      source,
      Text.translatable("commands.time.query.gametime", [{:long, game_time}]),
      false
    )

    wrap_long(game_time)
  end

  # ---- weather ----

  @doc "`/weather clear|rain|thunder [<duration>]`."
  def weather(%{literals: [kind]} = arguments, source) do
    {kind, range} =
      case kind do
        "clear" -> {:clear, 12_000..180_000}
        "rain" -> {:rain, 12_000..24_000}
        "thunder" -> {:thunder, 3_600..15_600}
      end

    duration = Map.get(arguments, "duration")
    configure!({:weather, kind, duration || Enum.random(range)})

    key =
      %{
        clear: "commands.weather.set.clear",
        rain: "commands.weather.set.rain",
        thunder: "commands.weather.set.thunder"
      }[kind]

    Feedback.success(source, Text.translatable(key))
    duration || -1
  end

  # ---- difficulty ----

  @levels %{"peaceful" => 0, "easy" => 1, "normal" => 2, "hard" => 3}

  @doc "`/difficulty [peaceful|easy|normal|hard]`."
  def difficulty(%{literals: [name]}, source),
    do: set_difficulty(source, Map.fetch!(@levels, name))

  def difficulty(_arguments, source) do
    {difficulty, _packet} = Clock.difficulty()

    Feedback.success(
      source,
      Text.translatable("commands.difficulty.query", [Names.difficulty(difficulty.level)]),
      false
    )

    difficulty.level
  end

  defp set_difficulty(source, level) do
    {difficulty, _packet} = Clock.difficulty()

    if difficulty.level == level,
      do: Error.fail!("commands.difficulty.failure", [Names.difficulty(level)])

    configure!({:difficulty, level, true})

    Feedback.success(
      source,
      Text.translatable("commands.difficulty.success", [Names.difficulty(level)])
    )

    0
  end

  # ---- game rules ----

  @doc "`/gamerule <rule> [<value>]`: the rule's value, or a new one (`GameRuleCommand`)."
  def gamerule(%{literals: [name]} = arguments, source) do
    rule = GameRules.find(name)

    case arguments do
      %{"value" => value} -> gamerule_set(rule, value, source)
      _ -> gamerule_query(rule, source)
    end
  end

  defp gamerule_query(rule, source) do
    value = GameRules.get(rule)

    Feedback.success(
      source,
      Text.translatable("commands.gamerule.query", [
        Atom.to_string(rule),
        GameRules.serialize(value)
      ]),
      false
    )

    GameRules.command_result(value)
  end

  defp gamerule_set(rule, value, source) do
    args = [Atom.to_string(rule), GameRules.serialize(value)]
    if GameRules.get(rule) == value, do: Error.fail!("commands.gamerule.not_set", args)

    if GameRules.set(rule, value) not in [:ok, :unchanged],
      do: Error.fail!("commands.gamerule.not_set", args)

    Feedback.success(source, Text.translatable("commands.gamerule.set", args))
    GameRules.command_result(value)
  end

  @doc """
  The client's game rule screen asks for every rule's value
  (`REQUEST_GAMERULE_VALUES`): a gamemaster gets them (`game_rule_values`).
  """
  def game_rule_values(%Source{player: %{pid: pid}} = source) do
    if source.level >= 2 do
      values = GameRules.values()

      packet =
        Valimc.Protocol.Packets.packet("game_rule_values", [
          Valimc.Protocol.Wire.varint(length(values)),
          for {rule, value} <- values do
            [
              Valimc.Protocol.Wire.string("minecraft:#{rule}"),
              Valimc.Protocol.Wire.string(GameRules.serialize(value))
            ]
          end
        ])

      Valimc.Player.PlayerList.deliver(pid, {:packet, packet})
    else
      Logger.warning("#{source.name} tried to request game rule values without permission")
    end

    :ok
  end

  @doc """
  The client's game rule screen sets rules (`set_game_rule`,
  `handleSetGameRule`): for a gamemaster, each known rule whose text parses is
  set, and every operator is told; the others are skipped.
  """
  def set_game_rules(%Source{} = source, entries) do
    if source.level >= 2 do
      for {name, text} <- entries do
        with rule when rule != nil <- GameRules.find(name),
             {:ok, value} <- GameRules.parse(rule, text),
             result when result in [:ok, :unchanged] <- GameRules.set(rule, value) do
          message =
            Text.translatable("commands.gamerule.set", [
              Atom.to_string(rule),
              GameRules.serialize(value)
            ])

          for player <- Valimc.Commands.Targets.online(),
              Valimc.Admin.Permissions.operator?(player),
              do: Feedback.tell(player, message)
        else
          nil -> Logger.warning("Received request to set unknown game rule: #{name}")
          _ -> :ok
        end
      end
    else
      Logger.warning("#{source.name} tried to set game rule values without permission")
    end

    :ok
  end

  # ---- blocks ----

  @doc """
  `/setblock <pos> <block> [keep|replace|strict]`: a box edit of one cell
  (`Valimc.World.BoxEdit`), refused at an unloaded position.
  """
  def setblock(%{"pos" => pos, "block" => %BlockInput{state: state} = block} = arguments, source) do
    {x, y, z} = position = Source.block_in_world!(source, pos)
    no_block_data!(block)
    keep = arguments.literals == ["keep"]

    edit!(source, [{position, position}], fn current ->
      if (keep and not air?(current[position])) or current[position] == state,
        do: Error.fail!("commands.setblock.failed")

      {%{position => state}, 1}
    end)

    Feedback.success(source, Text.translatable("commands.setblock.success", [x, y, z]))
    1
  end

  @doc """
  A box edit in the source's dimension: `plan` turns the current states of
  `boxes` (`[{min, max}]`) into `{edits, result}`; the edits commit all or
  nothing (planned again, at most three times, when a cell changed in between)
  and the result is returned.
  """
  def edit!(source, boxes, plan, attempts \\ 3) do
    current =
      Enum.reduce(boxes, %{}, fn {min, max}, current ->
        case BoxEdit.read(source.dimension, min, max) do
          {:ok, states} -> Map.merge(current, states)
          {:error, :unloaded} -> Error.fail!("argument.pos.unloaded")
        end
      end)

    {edits, result} = plan.(current)

    parts =
      Map.new(BoxEdit.by_region(edits), fn {key, cells} ->
        {key, %{edits: cells, expected: Map.take(current, Map.keys(cells))}}
      end)

    case BoxEdit.commit(source.dimension, parts) do
      :ok -> result
      {:error, :stale_revision} when attempts > 1 -> edit!(source, boxes, plan, attempts - 1)
      {:error, :unloaded} -> Error.fail!("argument.pos.unloaded")
      {:error, reason} -> unsupported!(reason)
    end
  end

  defp unsupported!(reason),
    do:
      Error.throw!(%Error{
        message: Text.literal("That block change is not supported yet (#{inspect(reason)})")
      })

  # Block-entity data from commands needs owner support per block entity.
  defp no_block_data!(%BlockInput{nbt: nbt}) when nbt in [nil, {:compound, %{}}], do: :ok
  defp no_block_data!(_), do: Error.refuse!("Block entity data in commands is not supported yet")

  @air ~w(air cave_air void_air)
  defp air?(state),
    do: Valimc.Data.Blocks.name(Valimc.Data.Blocks.block_id(state)) in @air

  @doc """
  `/fill <from> <to> <block> [mode]`: one box edit, all or nothing across the
  owners it spans; conditions (`keep`, the `replace` filter) hold for the
  states the edit commits over.
  """
  def fill(
        %{"from" => from, "to" => to, "block" => %BlockInput{state: state}} = arguments,
        source
      ) do
    {x1, y1, z1} = Source.block_in_world!(source, from)
    {x2, y2, z2} = Source.block_in_world!(source, to)
    {xa, xb} = Enum.min_max([x1, x2])
    {ya, yb} = Enum.min_max([y1, y2])
    {za, zb} = Enum.min_max([z1, z2])
    area = (xb - xa + 1) * (yb - ya + 1) * (zb - za + 1)
    limit = GameRules.get(:max_block_modifications)
    if area > limit, do: Error.fail!("commands.fill.toobig", [limit, {:long, area}])
    # `[replace [<filter>]] [strict]`, or one of `outline`, `hollow`, `keep`.
    mode =
      Enum.find_value(arguments.literals, :replace, fn
        "outline" -> :outline
        "hollow" -> :hollow
        "keep" -> :keep
        _ -> nil
      end)

    filter = arguments["filter"]
    air = Valimc.Data.Blocks.default_state("air")

    # The state each cell gets (`Mode.filter`), nil for an outline's interior.
    target = fn {x, y, z} ->
      shell = x in [xa, xb] or y in [ya, yb] or z in [za, zb]

      case mode do
        :outline -> if shell, do: state
        :hollow -> if shell, do: state, else: air
        _ -> state
      end
    end

    count =
      edit!(source, [{{xa, ya, za}, {xb, yb, zb}}], fn current ->
        edits =
          Enum.reduce(current, %{}, fn {position, block}, edits ->
            target = target.(position)

            if target != nil and block != target and (mode != :keep or air?(block)) and
                 (filter == nil or BlockInput.matches?(filter, block)),
               do: Map.put(edits, position, target),
               else: edits
          end)

        {edits, map_size(edits)}
      end)

    if count == 0, do: Error.fail!("commands.fill.failed")
    Feedback.success(source, Text.translatable("commands.fill.success", [count]))
    count
  end

  # ---- spawn, seed, locate ----

  @doc "`/setworldspawn [<pos> [<rotation>]]`."
  def setworldspawn(arguments, source) do
    position =
      case arguments do
        %{"pos" => pos} ->
          pos = Source.block_pos(source, pos)

          unless Valimc.Commands.Players.spawnable?(pos),
            do: Error.fail!("argument.pos.outofbounds")

          pos

        _ ->
          {x, y, z} = source.position
          {floor(x), floor(y), floor(z)}
      end

    {yaw, pitch} =
      case arguments do
        %{"rotation" => rotation} ->
          Valimc.Commands.Parser.Coordinates.rotation_of(rotation, source.rotation)

        _ ->
          {0.0, 0.0}
      end

    # Vanilla's `RespawnData.of(level.dimension(), pos, yaw, pitch)`.
    case Valimc.World.Spawn.set(source.dimension, position, yaw, pitch) do
      {:error, reason} -> Error.refuse!("The world spawn could not be saved (#{inspect(reason)})")
      _saved_or_unchanged -> :ok
    end

    {x, y, z} = position

    Feedback.success(
      source,
      Text.translatable("commands.setworldspawn.success", [
        x,
        y,
        z,
        {:float, yaw},
        {:float, pitch},
        Valimc.World.Dimension.name(source.dimension)
      ])
    )

    1
  end

  @doc "`/seed`: the world seed, copyable on click."
  def seed(_arguments, source) do
    seed =
      case Valimc.World.Spec.current() do
        %{settings: %{"seed" => seed}} -> seed
        _ -> nil
      end

    case seed do
      seed when is_integer(seed) ->
        text = Integer.to_string(seed)

        copy =
          Text.translatable("chat.square_brackets", [
            Text.literal(text)
            |> Text.style([
              {"color", "green"},
              {"click_event",
               {:compound,
                %{"action" => {:string, "copy_to_clipboard"}, "value" => {:string, text}}}},
              {"hover_event",
               {:compound,
                %{
                  "action" => {:string, "show_text"},
                  "value" => Text.translatable("chat.copy.click")
                }}},
              {"insertion", text}
            ])
          ])

        Feedback.success(source, Text.translatable("commands.seed.success", [copy]), false)
        <<low::signed-32>> = <<seed::32>>
        low

      _ ->
        Error.throw!(%Error{message: Text.literal("This flat preview world has no seed")})
    end
  end
end
