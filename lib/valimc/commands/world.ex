defmodule Valimc.Commands.World do
  @moduledoc """
  World commands (VMC-053c) after vanilla's command classes: `time` on vanilla's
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
  alias Valimc.Commands.{Feedback, Names, Source}
  alias Valimc.Data.{Environment, Grid}
  alias Valimc.Text
  alias Valimc.World.{BoxEdit, Clock, GameRules, Region}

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

  @doc "`/time [of <clock>] set|add|pause|resume|rate|query …` on vanilla's world clocks."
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
        {:resources, Environment.shown_markers(clock)}

      "timeline" ->
        {:resources, for({id, %{"clock" => ^clock}} <- Environment.timelines(), do: id)}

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

    case Environment.marker(id, marker) do
      nil ->
        Error.fail!("commands.time.no_time_marker_found", [marker, id])

      facts ->
        total = clock(id).total_ticks

        if Environment.at?(facts, total),
          do: Error.fail!("commands.time.set.already_at_time_marker", [id, marker])

        next = Environment.next(facts, total)
        configure!({id, :ticks, next})
        Feedback.success(source, Text.translatable("commands.time.set.time_marker", [id, marker]))
        wrap_long(next)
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
    facts = Environment.timeline(timeline)

    if facts["clock"] != id,
      do: Error.fail!("commands.time.wrong_timeline_for_clock", [timeline, id])

    total = clock(id).total_ticks
    period = facts["period_ticks"]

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
    game_time = Source.game_time(source)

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
  `/setblock <pos> <block> [destroy|keep|replace|strict]`: a box edit of one cell
  (`Valimc.World.BoxEdit`), refused at an unloaded position.
  """
  def setblock(%{"pos" => pos, "block" => %BlockInput{state: state} = block} = arguments, source) do
    {x, y, z} = position = Source.block_loaded!(source, pos)
    keep = arguments.literals == ["keep"]
    if arguments.literals == ["destroy"], do: destroy!(source, [position])

    strict = arguments.literals == ["strict"]

    placed =
      edit!(
        source,
        [{position, position}],
        fn current ->
          if keep and not air?(current[position]), do: Error.fail!("commands.setblock.failed")
          place([{position, block, []}], current, strict)
        end,
        strict: strict
      )

    # Destroying a block for air places nothing.
    if placed == [] and not (arguments.literals == ["destroy"] and air?(state)),
      do: Error.fail!("commands.setblock.failed")

    Feedback.success(source, Text.translatable("commands.setblock.success", [x, y, z]))
    1
  end

  @doc """
  A box edit in the source's dimension: `plan` turns the current states of
  `boxes` (`[{min, max}]`) into `{edits, result}`; the edits commit all or
  nothing (planned again, at most three times, when a cell changed in between)
  and the result is returned. What the replaced block entities held is gone.

  A plan with block entity data is `{edits, %{data: %{position => tag}, read:
  %{position => tag}}, result}` (`Valimc.World.BoxEdit`'s part), whose result
  is a function of the positions the data changed. With `steps` beside `data`
  the edits (which are then only checked and locked) are made by those, in
  their order, and the positions include those whose block they changed. With
  `strict: true` in `options` the edits start no updates.
  """
  def edit!(source, boxes, plan, options \\ []) do
    attempts = Keyword.get(options, :attempts, 3)
    strict = Keyword.get(options, :strict, false)

    current =
      Enum.reduce(boxes, %{}, fn box, current ->
        {:ok, states} = read!(source, box)
        Map.merge(current, states)
      end)

    {edits, %{data: data, read: read} = more, result} =
      case plan.(current) do
        {edits, result} -> {edits, %{data: %{}, read: %{}}, fn _ -> result end}
        planned -> planned
      end

    steps = Map.get(more, :steps, [])
    [cells, data, read] = Enum.map([edits, data, read], &BoxEdit.by_region/1)

    stepped =
      for step <- steps, uniq: true do
        {x, _, z} = elem(step, 1)
        Grid.region_key(Grid.chunk_key(x, z))
      end

    parts =
      for key <- Enum.uniq(Map.keys(cells) ++ Map.keys(data) ++ Map.keys(read) ++ stepped),
          into: %{} do
        edits = Map.get(cells, key, %{})

        {key,
         %{
           edits: edits,
           expected: Map.take(current, Map.keys(edits)),
           data: Map.get(data, key, %{}),
           read: Map.get(read, key, %{}),
           spill: :discard,
           strict: strict
         }}
      end

    case BoxEdit.load(source.dimension, parts, steps) do
      {:ok, loaded} ->
        result.(loaded)

      {:error, :stale_revision} when attempts > 1 ->
        edit!(source, boxes, plan, strict: strict, attempts: attempts - 1)

      {:error, :unloaded} ->
        Error.fail!("argument.pos.unloaded")

      {:error, reason} ->
        unsupported!(reason)
    end
  end

  @doc "The states of a box in the source's dimension, which must be loaded."
  def read!(source, {min, max}) do
    with {:error, :unloaded} <- BoxEdit.read(source.dimension, min, max),
         do: Error.fail!("argument.pos.unloaded")
  end

  defp unsupported!(reason),
    do:
      Error.throw!(%Error{
        message: Text.literal("That block change is not supported yet (#{inspect(reason)})")
      })

  @doc """
  The positions among `candidates` whose block in `current` matches the block
  predicate `filter` (nil matches all), its block entity's data included.
  """
  def matching(_source, nil, candidates, _current), do: candidates

  def matching(source, %BlockInput{nbt: nbt} = filter, candidates, current) do
    matching = Enum.filter(candidates, &BlockInput.matches?(filter, current[&1]))

    if nbt == nil do
      matching
    else
      holding =
        Enum.filter(
          matching,
          &(Valimc.Blocks.BlockEntityTypes.type_id(current[&1]) != nil)
        )

      data = block_data!(source, holding)
      Enum.filter(holding, &(data[&1] != nil and Valimc.Data.NBT.contains?(data[&1], nbt)))
    end
  end

  @doc "The compounds of the block entities at `positions` in the source's dimension."
  def block_data!(source, positions) do
    case BoxEdit.data(source.dimension, positions) do
      {:ok, data} -> data
      _ -> Error.fail!("argument.pos.unloaded")
    end
  end

  # At most this many blocks are destroyed in one run of an owner's rules.
  @destroyed 1024

  @doc "`Level.destroyBlock` of the blocks at `positions`, with what they drop or without: those destroyed."
  def destroy!(source, positions, drops? \\ true) do
    positions
    |> Enum.group_by(fn {x, _, z} -> Grid.region_key(Grid.chunk_key(x, z)) end)
    |> Enum.flat_map(fn {key, positions} ->
      positions
      |> Enum.chunk_every(@destroyed)
      |> Enum.flat_map(&destroy_run!(source, key, &1, if(drops?, do: [:drops], else: []), 50))
    end)
  end

  defp destroy_run!(source, key, positions, how, retries) do
    with {:ok, owner} <- Source.owner(source, key),
         {:ok, %{blocks: blocks}} <- Region.observe_blocks(owner, positions),
         edits =
           for(p <- positions, not air?(blocks[p]), do: {:edit, p, blocks[p], nil, nil, how}),
         {:ok, results} <- if(edits == [], do: {:ok, []}, else: Region.edit_blocks(owner, edits)) do
      for {edit, 1} <- Enum.zip(edits, results), do: elem(edit, 1)
    else
      {:error, {:retry, :region_busy}} when retries > 0 ->
        Process.sleep(5)
        destroy_run!(source, key, positions, how, retries - 1)

      {:error, {:retry, :region_busy}} ->
        unsupported!(:region_busy)

      _ ->
        Error.fail!("argument.pos.unloaded")
    end
  end

  # `BlockInput.place` of `inputs` (`{position, %BlockInput{}, unless}`, in
  # vanilla's order) over the `current` states, as `edit!/4` plans it: the
  # result is the positions that changed, their block or their block entity's
  # data. `unless`: a cell of the box is left alone as it is (`:not_planned`)
  # or once its block lost its support (`:not_emptied`).
  defp place(inputs, current, strict) do
    planned = for {_, _, unless} = input <- inputs, :not_planned not in unless, do: input

    edits =
      for {position, %{state: state}, _} <- planned,
          current[position] != state,
          into: %{},
          do: {position, state}

    data =
      for {position, %{nbt: nbt, state: state}, _} <- planned,
          nbt != nil,
          Valimc.Blocks.BlockEntityTypes.type_id(state) != nil,
          into: %{},
          do: {position, nbt}

    set = if strict, do: Map.keys(edits), else: []

    {edits, %{data: data, read: %{}, steps: if(strict, do: [], else: steps(inputs, current))},
     fn changed -> Enum.uniq(set ++ changed) end}
  end

  # The blocks one after another, each in the shape its neighbours give it;
  # then the neighbours of each hear of it.
  defp steps(inputs, current) do
    set =
      for {position, input, unless} <- inputs,
          do: {:step, position, input.state, current[position], named(input), [:shaped | unless]}

    set ++ for({position, input, _} <- inputs, do: {:settle, position, input.nbt != nil})
  end

  # The properties the command names, as bits in the block's order.
  defp named(%{properties: none}) when none == %{}, do: 0

  defp named(%{block: block, properties: properties}) do
    for {{name, _}, i} <- Enum.with_index(Valimc.Data.Blocks.definitions(block)),
        is_map_key(properties, name),
        reduce: 0,
        do: (bits -> bits + Bitwise.bsl(1, i))
  end

  @air ~w(air cave_air void_air)
  defp air?(state),
    do: Valimc.Data.Blocks.name(Valimc.Data.Blocks.block_id(state)) in @air

  @doc """
  `/fill <from> <to> <block> [mode]`: one box edit, all or nothing across the
  owners it spans; conditions (`keep`, the `replace` filter) hold for the
  states the edit commits over.
  """
  def fill(
        %{"from" => from, "to" => to, "block" => %BlockInput{} = block} = arguments,
        source
      ) do
    {x1, y1, z1} = Source.block_loaded!(source, from)
    {x2, y2, z2} = Source.block_loaded!(source, to)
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
        "destroy" -> :destroy
        _ -> nil
      end)

    filter = arguments["filter"]
    air = %BlockInput{block: "air", state: Valimc.Data.Blocks.default_state("air")}

    # The block each cell gets (`Mode.filter`), nil for an outline's interior.
    target = fn {x, y, z} ->
      shell = x in [xa, xb] or y in [ya, yb] or z in [za, zb]

      case mode do
        :outline -> if shell, do: block
        :hollow -> if shell, do: block, else: air
        _ -> block
      end
    end

    box = {{xa, ya, za}, {xb, yb, zb}}

    # The cells whose block passes `keep` or the filter.
    chosen = fn current ->
      cells = for {position, state} <- current, mode != :keep or air?(state), do: position
      matching(source, filter, cells, current)
    end

    # Vanilla's order: x first, then y, then z.
    ordered = &Enum.sort_by(&1, fn {x, y, z} -> {z, y, x} end)

    # Each cell is asked at its turn: one emptied by then passes as air does.
    empty = filter == nil or (filter.nbt == nil and BlockInput.matches?(filter, air.state))

    # What each cell of the box gets, less those left alone in any case.
    inputs = fn current ->
      chosen = MapSet.new(chosen.(current))

      for cell <- ordered.(Map.keys(current)),
          planned <- [MapSet.member?(chosen, cell)],
          planned or (empty and not air?(current[cell])),
          input = target.(cell),
          unless = if(planned, do: [], else: [:not_planned]),
          do: {cell, input, if(empty, do: unless, else: [:not_emptied | unless])}
    end

    strict = "strict" in arguments.literals

    count =
      if mode == :destroy do
        {:ok, current} = read!(source, box)
        cells = ordered.(chosen.(current))
        destroyed = MapSet.new(destroy!(source, cells))

        # Those another's fall emptied are asked again.
        cells =
          Enum.filter(cells, &(empty or air?(current[&1]) or MapSet.member?(destroyed, &1)))

        changed =
          edit!(source, [box], &place(for(cell <- cells, do: {cell, block, []}), &1, false))

        MapSet.size(MapSet.union(destroyed, MapSet.new(changed)))
      else
        length(edit!(source, [box], &place(inputs.(&1), &1, strict), strict: strict))
      end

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
