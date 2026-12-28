defmodule Valimc.World.ClockRecord do
  @moduledoc """
  Small checksummed world clock snapshots; private preview format, not vanilla saved-data NBT.

  Clocks are kept by name: which there are is up to the world's packs (VMC-008c3), and
  `known/1` leaves those that are there.
  """
  alias Valimc.Data.{Registries, Tags, Version}
  alias Valimc.World.{Border, ClockState, Difficulty, Weather}
  # The clocks of versions 4 and 5, which wrote no names.
  @named_before ~w(minecraft:overworld minecraft:the_end)
  @dimensions ~w(minecraft:overworld minecraft:the_nether minecraft:the_end)
  @max_bytes 1_048_576

  @doc "The names of the clocks there are."
  def names, do: Registries.names(Tags.current(), "minecraft:world_clock")
  def max_bytes, do: @max_bytes

  def new,
    do: %{
      game_time: 0,
      advance_time: true,
      clocks: Map.new(names(), &{&1, %ClockState{}}),
      weather: Weather.new(),
      difficulty: %Difficulty{},
      natural_regeneration: true,
      borders: %{"minecraft:overworld" => Border.new()}
    }

  @doc "`data` with the clocks there are: one a pack brought starts, one of a pack that is gone goes."
  def known(data),
    do: %{data | clocks: Map.new(names(), &{&1, data.clocks[&1] || %ClockState{}})}

  @doc "Dimensions that can hold a world border."
  def dimensions, do: @dimensions

  def valid?(%{
        game_time: time,
        advance_time: advance,
        clocks: clocks,
        weather: weather,
        difficulty: difficulty,
        natural_regeneration: regeneration,
        borders: borders
      }) do
    is_integer(time) and time in -9_223_372_036_854_775_808..9_223_372_036_854_775_807 and
      is_boolean(advance) and is_map(clocks) and map_size(clocks) < 65_536 and
      Enum.all?(clocks, fn {name, clock} ->
        is_binary(name) and byte_size(name) < 65_536 and ClockState.valid?(clock)
      end) and Weather.valid?(weather) and
      Difficulty.valid?(difficulty) and is_boolean(regeneration) and is_map(borders) and
      Enum.all?(borders, fn {name, border} -> name in @dimensions and Border.valid?(border) end)
  end

  def valid?(_), do: false

  def tick(data) do
    clocks =
      if data.advance_time,
        do: Map.new(data.clocks, fn {name, clock} -> {name, ClockState.tick(clock)} end),
        else: data.clocks

    %{
      data
      | game_time: ClockState.long(data.game_time + 1),
        clocks: clocks,
        weather: Weather.tick(data.weather),
        borders: Map.new(data.borders, fn {name, border} -> {name, Border.tick(border)} end)
    }
  end

  def encode(data) do
    if valid?(data) do
      entries =
        Enum.map(Enum.sort(data.clocks), fn {name, clock} ->
          <<byte_size(name)::16, name::binary, clock.total_ticks::signed-64,
            clock.partial_tick::float-32, clock.rate::float-32, if(clock.paused, do: 1, else: 0)>>
        end)

      body =
        IO.iodata_to_binary([
          <<"VMCLOCK", 6, Version.data_version()::32, data.game_time::signed-64,
            if(data.advance_time, do: 1, else: 0), map_size(data.clocks)::16>>,
          entries,
          weather_bytes(data.weather),
          <<data.difficulty.level, if(data.difficulty.locked, do: 1, else: 0),
            if(data.natural_regeneration, do: 1, else: 0)>>,
          borders_bytes(data.borders)
        ])

      {:ok, body <> :crypto.hash(:sha256, body)}
    else
      {:error, :invalid_clock_state}
    end
  end

  # Records written before M1 (versions 1–3) are no longer read (VMC-076g).
  def decode(<<"VMCLOCK", version, _::binary>>) when version in 1..3,
    do: {:error, :unsupported_clock_file}

  def decode(bytes) when is_binary(bytes) and byte_size(bytes) <= @max_bytes do
    body_size = byte_size(bytes) - 32
    <<body::binary-size(^body_size), checksum::binary-size(32)>> = bytes
    true = checksum == :crypto.hash(:sha256, body)
    <<"VMCLOCK", version, _data_version::32, time::signed-64, advance, entries::binary>> = body
    true = version in [4, 5, 6]
    true = advance in [0, 1]
    {names, entries} = named(version, entries)

    {clocks, weather_bytes} =
      Enum.reduce(names, {%{}, entries}, fn name, {acc, rest} ->
        {name, rest} = named(name, rest)
        <<total::signed-64, partial::float-32, rate::float-32, paused, tail::binary>> = rest
        true = paused in [0, 1]

        {Map.put(acc, name, %ClockState{
           total_ticks: total,
           partial_tick: partial,
           rate: rate,
           paused: paused == 1
         }), tail}
      end)

    {borders, weather_bytes} =
      if version >= 5 do
        <<environment::binary-size(26), borders::binary>> = weather_bytes
        {read_borders(borders, time), environment}
      else
        {%{"minecraft:overworld" => Border.new()}, weather_bytes}
      end

    <<weather_bytes::binary-size(23), level, locked, regeneration>> = weather_bytes
    true = locked in [0, 1] and regeneration in [0, 1]
    weather = read_weather(weather_bytes)
    difficulty = %Difficulty{level: level, locked: locked == 1}

    data = %{
      game_time: time,
      advance_time: advance == 1,
      clocks: clocks,
      weather: weather,
      difficulty: difficulty,
      natural_regeneration: regeneration == 1,
      borders: borders
    }

    true = valid?(data)
    {:ok, data}
  rescue
    _ -> {:error, :invalid_clock_file}
  end

  def decode(_), do: {:error, :invalid_clock_file}

  # What names come, and then each before its clock where the file has them.
  defp named(6, <<count::16, entries::binary>>), do: {List.duplicate(nil, count), entries}
  defp named(version, <<2, entries::binary>>) when version in [4, 5], do: {@named_before, entries}

  defp named(nil, <<size::16, name::binary-size(size), rest::binary>>), do: {name, rest}
  defp named(name, rest) when is_binary(name), do: {name, rest}

  defp borders_bytes(borders) do
    entries =
      for {name, border} <- Enum.sort(borders),
          do: [byte_size(name), name, Border.encode(border)]

    [map_size(borders) | entries]
  end

  defp read_borders(<<count, entries::binary>>, game_time) do
    {borders, <<>>} =
      Enum.reduce(1..count//1, {%{}, entries}, fn _, {acc, rest} ->
        <<size, name::binary-size(size), settings::binary-size(64), tail::binary>> = rest
        true = name in @dimensions and not is_map_key(acc, name)
        {:ok, border} = Border.decode(settings, game_time)
        {Map.put(acc, name, border), tail}
      end)

    Map.put_new(borders, "minecraft:overworld", Border.new())
  end

  defp weather_bytes(weather) do
    <<weather.clear_time::signed-32, weather.rain_time::signed-32,
      weather.thunder_time::signed-32, if(weather.raining, do: 1, else: 0),
      if(weather.thundering, do: 1, else: 0), if(weather.advance_weather, do: 1, else: 0),
      weather.random_seed::64>>
  end

  defp read_weather(
         <<clear::signed-32, rain::signed-32, thunder::signed-32, raining, thundering, advance,
           seed::64>>
       ) do
    true = raining in [0, 1] and thundering in [0, 1] and advance in [0, 1]

    Weather.prepare(%Weather{
      clear_time: clear,
      rain_time: rain,
      thunder_time: thunder,
      raining: raining == 1,
      thundering: thundering == 1,
      advance_weather: advance == 1,
      random_seed: seed
    })
  end
end
