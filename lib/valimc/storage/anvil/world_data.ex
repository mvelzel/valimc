defmodule Valimc.Storage.Anvil.WorldData do
  @moduledoc """
  What a vanilla world saves beside its chunks, entities and players, and
  ValiMC's form of it, for import and export (VMC-055c): the game time, default
  game mode and difficulty of `level.dat`, and the saved data files (gzip NBT
  `{data, DataVersion}`) of the game rules, the weather, the world clocks, the
  random sequences, the stopwatches and the wandering trader's timer, and per dimension of the world border,
  the forced chunks and the End's dragon fight.

  A file that is missing or does not read leaves its part as in a new world,
  as in vanilla; `import/3` names the ones that do not read, which the import
  keeps for an export. What a file holds that ValiMC has no place for (a data
  pack's rule) comes back from that kept file.
  """
  alias Valimc.Data.NBT
  alias Valimc.Storage.{DataFix, DurableFile, Schema}

  alias Valimc.World.{
    Border,
    ClockRecord,
    ClockState,
    ClockStore,
    Difficulty,
    Dimension,
    ForcedChunks,
    GameRules,
    RandomSequences,
    Settings,
    Stopwatches,
    TraderTimer,
    Weather
  }

  alias Valimc.World.Dragon.Fight

  @modes ~w(survival creative adventure spectator)a
  @difficulties ~w(peaceful easy normal hard)
  @stages %{
    start: "start",
    preparing: "preparing_to_summon_pillars",
    pillars: "summoning_pillars",
    summoning: "summoning_dragon"
  }
  # `ChunkMap.FORCED_TICKET_LEVEL`.
  @forced_level 31
  @default_border Border.new()

  defp file(name), do: "data/minecraft/#{name}.dat"

  defp file(name, dimension),
    do: "dimensions/minecraft/#{dimension}/data/minecraft/#{name}.dat"

  # ## Import

  @doc """
  The world data of the vanilla world at `source`, whose `level.dat` holds
  `level` and whose spawn is `spawn`, written into the new ValiMC world at
  `base`: `[{file, reason}]` for each that does not read.
  """
  def import(source, base, level, spawn) do
    # Each part's reading, by its file; `none` stands in for one without.
    parts = [
      rules: {file("game_rules"), &rules/1, %{}},
      weather: {file("weather"), &weather/1, Weather.new()},
      clocks: {file("world_clocks"), &clocks/1, ClockRecord.new().clocks},
      sequences: {file("random_sequences"), &sequences/1, nil},
      stopwatches: {file("stopwatches"), &stopwatches/1, %{}},
      trader: {file("wandering_trader"), &trader/1, TraderTimer.new()}
    ]

    time = long(level["Time"], 0)

    dimensions =
      for dimension <- Dimension.ids(),
          part <- [
            {{:border, dimension},
             {file("world_border", dimension), &border(&1, time), @default_border}},
            {{:forced, dimension}, {file("chunk_tickets", dimension), &forced/1, []}}
          ],
          do: part

    {read, errors} =
      Enum.reduce(parts ++ dimensions, {%{}, []}, fn {part, {file, read, none}}, {all, errors} ->
        case read(source, file, read) do
          {:ok, value} -> {Map.put(all, part, value), errors}
          :none -> {Map.put(all, part, none), errors}
          {:error, reason} -> {Map.put(all, part, none), [{file, reason} | errors]}
        end
      end)

    {clock_rules, rules} = Map.split(read.rules, Map.keys(GameRules.clock()))
    clock_rule = &Map.get(clock_rules, &1, GameRules.default(&1))

    settings = %{
      spawn: spawn,
      default_game_mode: Enum.at(@modes, int(level["GameType"], 0)) || :survival,
      game_rules: rules
    }

    hardcore = hardcore?(level["difficulty_settings"])
    settings = if hardcore, do: Map.put(settings, :hardcore, true), else: settings
    :ok = Settings.write(base, settings)

    record = %{
      game_time: time,
      advance_time: clock_rule.(:advance_time),
      clocks: read.clocks,
      weather: Weather.prepare(%{read.weather | advance_weather: clock_rule.(:advance_weather)}),
      difficulty: difficulty(level["difficulty_settings"]),
      natural_regeneration: clock_rule.(:natural_health_regeneration),
      borders: Map.new(Dimension.ids(), &{Dimension.name(&1), read[{:border, &1}]})
    }

    {:ok, bytes} = ClockRecord.encode(record)
    :ok = DurableFile.write(ClockStore.path(base), bytes)

    with {sequences, how} <- read.sequences, do: :ok = RandomSequences.write(base, sequences, how)

    if read.stopwatches != %{}, do: :ok = Stopwatches.write(base, read.stopwatches)
    :ok = TraderTimer.write(base, read.trader)

    for dimension <- Dimension.ids(), chunks = read[{:forced, dimension}], chunks != [] do
      :ok = ForcedChunks.write(base, dimension, chunks)
    end

    Enum.reverse(errors)
  end

  @doc """
  The dragon fight of the vanilla world at `source`, for a world of `seed`:
  `{:ok, fight}`, `{:ok, nil}` without one or `{:error, {file, reason}}`.
  """
  def fight(source, seed) do
    file = file("ender_dragon_fight", :the_end)

    case read(source, file, &fight_of(&1, seed)) do
      :none -> {:ok, nil}
      {:error, reason} -> {:error, {file, reason}}
      fight -> fight
    end
  end

  defp read(source, file, convert) do
    with {:ok, bytes} <- File.read(Path.join(source, file)),
         {:ok, {:compound, root} = tag} <- NBT.read_compressed(bytes, :gzip),
         {:ok, _} <- DataFix.readable(:data, tag),
         {:compound, data} <- root["data"] do
      {:ok, convert.(data)}
    else
      {:error, :enoent} -> :none
      {:error, _} = error -> error
      _ -> {:error, :no_data}
    end
  rescue
    error -> {:error, {:unreadable, Exception.message(error)}}
  end

  defp rules(data) do
    for {name, tag} <- data,
        rule = GameRules.find(name),
        value <- [if(GameRules.spec(rule).type == :bool, do: flag(tag), else: int(tag, nil))],
        GameRules.valid?(rule, value) or raise("the rule #{name} takes no #{inspect(tag)}"),
        into: %{},
        do: {rule, value}
  end

  defp weather(data) do
    %{
      Weather.new()
      | clear_time: int(data["clear_weather_time"], 0),
        rain_time: int(data["rain_time"], 0),
        thunder_time: int(data["thunder_time"], 0),
        raining: flag(data["raining"]) == true,
        thundering: flag(data["thundering"]) == true
    }
  end

  defp clocks(data) do
    # Also those of packs, which only the server's start knows (`ClockRecord.known/1`).
    given = for {name, {:compound, _}} <- data, into: %{}, do: {name, %ClockState{}}

    Map.new(Map.merge(ClockRecord.new().clocks, given), fn {name, none} ->
      with {:compound, clock} <- data[name],
           state = %ClockState{
             total_ticks: long(clock["total_ticks"], 0),
             partial_tick: float(clock["partial_tick"], 0.0),
             rate: float(clock["rate"], 1.0),
             paused: flag(clock["paused"]) == true
           },
           true <- ClockState.valid?(state) || raise("the clock #{name} is out of range"),
           do: {name, state},
           else: (_ -> {name, none})
    end)
  end

  defp sequences(data) do
    {:compound, sequences} = data["sequences"]

    sources =
      Map.new(sequences, fn {id, {:compound, %{"source" => {:long_array, state}}}} ->
        <<lo::signed-64, hi::signed-64>> = state
        {id, {lo, hi}}
      end)

    how = %{
      salt: int(data["salt"], 0),
      world_seed: flag(data["include_world_seed"]) != false,
      id: flag(data["include_sequence_id"]) != false
    }

    {sources, how}
  end

  defp stopwatches(data) do
    {:compound, watches} = data["stopwatches"]
    Map.new(watches, fn {id, {:long, elapsed}} -> {id, elapsed} end)
  end

  defp trader(data) do
    new = TraderTimer.new()

    %{
      spawn_delay: int(data["spawn_delay"], new.spawn_delay),
      spawn_chance: int(data["spawn_chance"], new.spawn_chance)
    }
  end

  defp border(data, time) do
    double = fn name ->
      {:double, <<value::float-64>>} = data[name]
      value
    end

    {:ok, border} =
      Border.decode(
        <<double.("center_x")::float-64, double.("center_z")::float-64,
          double.("damage_per_block")::float-64, double.("safe_zone")::float-64,
          int(data["warning_blocks"], 5)::signed-32, int(data["warning_time"], 300)::signed-32,
          double.("size")::float-64, long(data["lerp_time"], 0)::signed-64,
          double.("lerp_target")::float-64>>,
        time
      )

    border
  end

  # Of the tickets vanilla saves, those of portals run out by themselves.
  defp forced(data) do
    for {:compound, %{"type" => {:string, "minecraft:forced"}, "chunk_pos" => at}} <-
          NBT.items(data["tickets"] || NBT.list([])),
        {:int_array, <<x::signed-32, z::signed-32>>} = at,
        uniq: true,
        do: {x, z}
  end

  defp fight_of(data, seed) do
    fresh = Fight.new(seed)
    gateways = ints(data["gateways"])
    podium = position(data["exit_portal_location"])
    killed = flag(data["dragon_killed"]) == true
    stage = with {:string, name} <- data["respawn_stage"], do: stage(name)

    %{
      fresh
      | dragon: uuid(data["dragon_uuid"]),
        podium: podium,
        killed: killed,
        previous_kill: flag(data["previously_killed"]) == true,
        gateways: if(gateways == [], do: fresh.gateways, else: gateways),
        stage: stage,
        time: if(stage, do: max(int(data["respawn_time"], 0), 0), else: 0),
        crystals: for(tag <- NBT.items(data["respawn_crystals"] || NBT.list([])), do: uuid(tag)),
        # A living dragon's podium is found again when its place is not known.
        initialized: flag(data["needs_state_scanning"]) == false and (killed or podium != nil)
    }
  end

  defp stage(name), do: Enum.find_value(@stages, fn {stage, n} -> n == name && stage end)

  defp difficulty({:compound, settings}) do
    level =
      with {:string, name} <- settings["difficulty"],
           do: Enum.find_index(@difficulties, &(&1 == name))

    %Difficulty{
      level: if(is_integer(level), do: level, else: 2),
      locked: flag(settings["locked"]) == true
    }
  end

  defp difficulty(_none), do: %Difficulty{level: 2}

  defp hardcore?({:compound, settings}), do: flag(settings["hardcore"]) == true
  defp hardcore?(_none), do: false

  # ## Export

  @doc """
  Writes the world data of the ValiMC world at `source`, with the End's
  `fight` (nil: none), into the vanilla world at `destination`, over what an
  import kept of it (`source`'s `vanilla/`).
  """
  def export(source, destination, fight) do
    with {:ok, record} <- clock(source),
         {:ok, settings} <- Settings.read(source),
         {:ok, sequences, how} <- RandomSequences.read(source) do
      files =
        [
          {file("game_rules"), rule_tags(record, Map.get(settings, :game_rules, %{})), :over},
          {file("weather"), weather_tags(record.weather), :whole},
          {file("world_clocks"), Map.new(record.clocks, &clock_tag/1), :over},
          {file("random_sequences"), sequence_tags(sequences, how), :whole},
          {file("stopwatches"),
           %{
             "stopwatches" =>
               {:compound,
                Map.new(Stopwatches.read(source), fn {id, elapsed} -> {id, {:long, elapsed}} end)}
           }, :whole},
          {file("wandering_trader"), trader_tags(TraderTimer.read(source)), :whole}
        ] ++
          for(
            dimension <- Dimension.ids(),
            file <- [
              {file("world_border", dimension),
               border_tags(record.borders[Dimension.name(dimension)] || @default_border), :whole},
              {file("chunk_tickets", dimension),
               ticket_tags(ForcedChunks.read(source, dimension)), :whole}
            ],
            do: file
          ) ++
          if(fight,
            do: [{file("ender_dragon_fight", :the_end), fight_tags(fight), :whole}],
            else: []
          )

      Enum.reduce_while(files, :ok, fn {file, data, how}, :ok ->
        kept = if how == :over, do: kept(source, file), else: %{}

        case write(Path.join(destination, file), Map.merge(kept, data)) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)
    end
  end

  @doc "`level.dat`'s `fields` with the world's time, default game mode and difficulty."
  def level(source, fields) do
    with {:ok, record} <- clock(source), {:ok, settings} <- Settings.read(source) do
      mode = Map.get(settings, :default_game_mode, Settings.defaults().default_game_mode)

      kept =
        case fields["difficulty_settings"] do
          {:compound, kept} -> kept
          _ -> %{}
        end

      difficulty = %{
        "difficulty" => {:string, Enum.at(@difficulties, record.difficulty.level)},
        "locked" => tag(record.difficulty.locked),
        "hardcore" => tag(Map.get(settings, :hardcore, false))
      }

      {:ok,
       Map.merge(fields, %{
         "Time" => {:long, record.game_time},
         "GameType" => {:int, Enum.find_index(@modes, &(&1 == mode))},
         "difficulty_settings" => {:compound, Map.merge(kept, difficulty)}
       })}
    end
  end

  defp clock(source) do
    case File.read(ClockStore.path(source)) do
      {:ok, bytes} -> ClockRecord.decode(bytes)
      {:error, :enoent} -> {:ok, ClockRecord.new()}
      error -> error
    end
  end

  # What an import kept of `file`, nothing where it does not read.
  defp kept(source, file) do
    case read(Path.join(source, "vanilla"), file, & &1) do
      {:ok, data} -> data
      _ -> %{}
    end
  end

  defp write(path, data) do
    root =
      {:compound, %{"data" => {:compound, data}, "DataVersion" => {:int, Schema.data_version()}}}

    File.mkdir_p!(Path.dirname(path))
    DurableFile.write(path, NBT.write_compressed(root, :gzip))
  end

  defp rule_tags(record, stored) do
    clock = %{
      advance_time: record.advance_time,
      advance_weather: record.weather.advance_weather,
      natural_health_regeneration: record.natural_regeneration
    }

    for rule <- GameRules.names(), into: %{} do
      value = Map.get_lazy(clock, rule, fn -> GameRules.stored(stored, rule) end)
      {"minecraft:#{rule}", if(is_boolean(value), do: tag(value), else: {:int, value})}
    end
  end

  defp weather_tags(weather) do
    %{
      "clear_weather_time" => {:int, weather.clear_time},
      "rain_time" => {:int, weather.rain_time},
      "thunder_time" => {:int, weather.thunder_time},
      "raining" => tag(weather.raining),
      "thundering" => tag(weather.thundering)
    }
  end

  defp clock_tag({name, clock}) do
    {name,
     {:compound,
      %{
        "total_ticks" => {:long, clock.total_ticks},
        "partial_tick" => NBT.float(clock.partial_tick),
        "rate" => NBT.float(clock.rate),
        "paused" => tag(clock.paused)
      }}}
  end

  defp sequence_tags(sequences, how) do
    %{
      "salt" => {:int, how.salt},
      "include_world_seed" => tag(how.world_seed),
      "include_sequence_id" => tag(how.id),
      "sequences" =>
        {:compound,
         Map.new(sequences, fn {id, {lo, hi}} ->
           {id, {:compound, %{"source" => {:long_array, <<lo::64, hi::64>>}}}}
         end)}
    }
  end

  defp trader_tags(%{spawn_delay: delay, spawn_chance: chance}),
    do: %{"spawn_delay" => {:int, delay}, "spawn_chance" => {:int, chance}}

  defp border_tags(border) do
    %{
      "center_x" => NBT.double(border.center_x),
      "center_z" => NBT.double(border.center_z),
      "damage_per_block" => NBT.double(border.damage_per_block),
      "safe_zone" => NBT.double(border.safe_zone),
      "warning_blocks" => {:int, border.warning_blocks},
      "warning_time" => {:int, border.warning_time},
      "size" => NBT.double(Border.size(border)),
      "lerp_time" => {:long, Border.lerp_time(border)},
      "lerp_target" => NBT.double(Border.lerp_target(border))
    }
  end

  defp ticket_tags(chunks) do
    tickets =
      for {x, z} <- Enum.sort(chunks) do
        {:compound,
         %{
           "chunk_pos" => {:int_array, <<x::signed-32, z::signed-32>>},
           "type" => {:string, "minecraft:forced"},
           "level" => {:int, @forced_level}
         }}
      end

    %{"tickets" => NBT.list(tickets)}
  end

  defp fight_tags(fight) do
    known = %{
      "dragon_uuid" => fight.dragon && {:int_array, fight.dragon},
      "exit_portal_location" => with({x, y, z} <- fight.podium, do: cell(x, y, z)),
      "respawn_stage" => fight.stage && {:string, @stages[fight.stage]}
    }

    known
    |> Map.reject(fn {_, tag} -> tag == nil end)
    |> Map.merge(%{
      "needs_state_scanning" => tag(not fight.initialized),
      "dragon_killed" => tag(fight.killed),
      "previously_killed" => tag(fight.previous_kill),
      "respawn_time" => {:int, fight.time},
      "gateways" => NBT.list(for index <- fight.gateways, do: {:int, index}),
      "respawn_crystals" => NBT.list(for uuid <- fight.crystals, do: {:int_array, uuid})
    })
  end

  # ## Values

  defp cell(x, y, z), do: {:int_array, <<x::signed-32, y::signed-32, z::signed-32>>}

  defp position({:int_array, <<x::signed-32, y::signed-32, z::signed-32>>}), do: {x, y, z}
  defp position(_), do: nil

  defp uuid({:int_array, <<_::128>> = uuid}), do: uuid
  defp uuid(nil), do: nil

  defp ints({:int_array, bytes}), do: for(<<n::signed-32 <- bytes>>, n in 0..19, do: n)
  defp ints(nil), do: []
  defp ints(list), do: for({:int, n} <- NBT.items(list), n in 0..19, do: n)

  defp tag(value) when is_boolean(value), do: {:byte, if(value, do: 1, else: 0)}

  defp flag({:byte, value}), do: value != 0
  defp flag(_), do: nil

  defp int({kind, value}, _) when kind in [:byte, :short, :int], do: value
  defp int(_, default), do: default

  defp long({kind, value}, _) when kind in [:byte, :short, :int, :long], do: value
  defp long(_, default), do: default

  defp float({:float, <<value::float-32>>}, _), do: value
  defp float({:double, <<value::float-64>>}, _), do: value
  defp float(_, default), do: default
end
