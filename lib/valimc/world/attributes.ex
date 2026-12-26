defmodule Valimc.World.Attributes do
  @moduledoc """
  Environment attributes (`EnvironmentAttributeSystem`, VMC-053r8): what a place and the
  time say about what happens there, such as whether monsters burn or how far the sky lights.

  A value starts as the attribute's own, then the dimension's type changes it, then the biome,
  then each timeline the dimension follows by its clock, and at last rain and thunder. All of
  them come from the world's packs. The first two steps are made once for the tags in force;
  only time and weather are worked out when a value is asked for.

  What asks without a place gets the value without a biome, as vanilla's dimension value.

  A test of a pack may ask for more timelines (`timeline_attributes`, VMC-053r7). They change
  a dimension's values after all else, for as long as the test runs (`add/2`).
  """
  use Valimc.Data.Tags
  alias Valimc.Data.{AttributeValues, Environment, Float32, Registries, TagFacts}
  alias Valimc.Living.LocalDifficulty
  alias Valimc.World.{Clock, Dimension, View}

  @type moment :: %{
          clocks: %{String.t() => integer()},
          rain: float(),
          thunder: float()
        }

  @added {__MODULE__, :added}

  @type added :: %{(attribute :: String.t()) => [{clock :: String.t(), track :: map()}]}

  @doc "What the timelines `names` change, for `add/2`."
  @spec changed_by([String.t()]) :: added()
  def changed_by(names) do
    timelines = for name <- names, do: Environment.timeline(name)
    attributes = for %{"tracks" => tracks} <- timelines, {name, _} <- tracks, uniq: true, do: name
    Map.new(attributes, &{&1, AttributeValues.tracks(&1, timelines)})
  end

  @doc "What `add/2` made part of `dimension`, `%{}` if nothing."
  @spec added(atom()) :: added()
  def added(dimension), do: :persistent_term.get(@added, %{}) |> Map.get(dimension, %{})

  @doc "Lets `added` change the values of `dimension` last, in place of what was added before."
  @spec add(atom(), added()) :: :ok
  def add(dimension, added) do
    all = :persistent_term.get(@added, %{})

    :persistent_term.put(
      @added,
      if(added == %{}, do: Map.delete(all, dimension), else: Map.put(all, dimension, added))
    )
  end

  # `%{dimension type => %{attribute => steps}}`
  tagged programs(tags) do
    facts = TagFacts.read!("registry/environment.json", tags)
    of_biomes = TagFacts.read!("registry/biome_attributes.json", tags)

    biomes =
      for name <- Registries.names(tags, "minecraft:worldgen/biome"),
          {attribute, entry} <- of_biomes[name] || %{} do
        {attribute, {Registries.id(tags, "minecraft:worldgen/biome", name), entry}}
      end
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    for {name, type} <- facts["dimension_types"], into: %{} do
      timelines = for name <- Environment.followed(tags, type), do: facts["timelines"][name]

      {name,
       Map.new(facts["attributes"], fn {attribute, _} ->
         {attribute,
          AttributeValues.steps(
            attribute,
            type,
            biomes[attribute] || [],
            timelines,
            facts["weather"]
          )}
       end)}
    end
  end

  @doc "The time and weather of `dimension` now."
  @spec moment(atom()) :: moment()
  def moment(dimension) do
    if weather?(dimension) do
      %{rain_level: rain, thunder_level: thunder} = Clock.overworld_weather()
      %{clocks: Clock.ticks(), rain: rain, thunder: Float32.round(thunder * rain)}
    else
      %{clocks: Clock.ticks(), rain: 0.0, thunder: 0.0}
    end
  end

  @doc "`Level.canHaveWeather`"
  def weather?(:the_end), do: false

  def weather?(dimension) do
    facts = Dimension.facts(dimension)
    facts.sky_light and not facts.ceiling
  end

  @doc """
  The value of `attribute` in `dimension` now: where `biome` (a network id) is, or without a
  place.
  """
  def value(dimension, attribute, biome \\ nil) do
    steps = here(dimension, attribute)
    now(steps, Map.get(steps.biomes, biome, steps.base), moment(steps, dimension))
  end

  defp steps(type, attribute), do: programs() |> Map.fetch!(type) |> Map.fetch!(attribute)

  # The steps in `dimension`, with what a test added.
  defp here(dimension, attribute) do
    steps = steps(Dimension.facts(dimension).type, attribute)

    case added(dimension) do
      %{^attribute => tracks} -> Map.put(steps, :added, tracks)
      _ -> steps
    end
  end

  # Most attributes ask for neither the time nor the weather.
  defp moment(%{tracks: [], weather: weather} = steps, _dimension)
       when weather == %{} and not is_map_key(steps, :added),
       do: %{clocks: %{}, rain: 0.0, thunder: 0.0}

  defp moment(_steps, dimension), do: moment(dimension)

  @doc "The value of `attribute` at a position of `dimension` now, by the chunks groups publish."
  def at(dimension, attribute, position) do
    %{biomes: biomes, about: about} = here(dimension, attribute)

    biome =
      if biomes != %{} do
        {x, y, z} = position
        view = View.new(dimension)

        found =
          if about["exact_biome"],
            do: View.biome(view, {floor(x), floor(y), floor(z)}),
            else: View.plain_biome(view, position)

        with {:ok, id} <- found, do: id
      end

    value(dimension, attribute, biome)
  end

  @doc "`value/3` in a dimension of the type `type` at `moment`."
  def value_in(type, attribute, biome, moment) do
    steps = steps(type, attribute)
    now(steps, Map.get(steps.biomes, biome, steps.base), moment)
  end

  @doc """
  The value of `attribute` everywhere in `dimension`, for rules that look at many places:
  `{value, [{biome, value}]}`, the biomes being those where it is another.
  """
  def everywhere(dimension, attribute) do
    steps = here(dimension, attribute)
    everywhere_at(steps, moment(steps, dimension))
  end

  @doc "`everywhere/2` at `moment`."
  def everywhere(dimension, attribute, moment),
    do: everywhere_at(here(dimension, attribute), moment)

  @doc "`everywhere/2` in a dimension of the type `type` at `moment`."
  def everywhere_in(type, attribute, moment), do: everywhere_at(steps(type, attribute), moment)

  defp everywhere_at(steps, moment) do
    base = now(steps, steps.base, moment)

    others =
      for {biome, start} <- steps.biomes,
          start != steps.base,
          value = now(steps, start, moment),
          value != base,
          do: {biome, value}

    {base, others}
  end

  @doc """
  What `attribute`, whose value changes at once and not with the weather, is in dimensions
  of the type `type` under `tags`: the turns its timelines take it through and what was
  `added/1` of it, for each its value in every one of `biomes` (network ids). `turn/4` says
  which it is in.
  """
  def turns(type, attribute, biomes, tags, added \\ %{}) do
    steps = __tagged__(:programs, tags) |> Map.fetch!(type) |> Map.fetch!(attribute)
    tracks = steps.tracks ++ Map.get(added, attribute, [])

    for changes <- Enum.reduce(Enum.reverse(tracks), [[]], &each_change/2) do
      Map.new(biomes, fn biome ->
        start = Map.get(steps.biomes, biome, steps.base)
        {biome, Enum.reduce(changes, start, &AttributeValues.apply_change(steps.type, &2, &1))}
      end)
    end
  end

  defp each_change({_clock, track}, after_it),
    do: for(change <- AttributeValues.changes(track), rest <- after_it, do: [change | rest])

  @doc "Which of `turns/5` `attribute` is in at `moment`."
  def turn(type, attribute, %{clocks: clocks}, added \\ %{}) do
    tracks = steps(type, attribute).tracks ++ Map.get(added, attribute, [])

    Enum.reduce(tracks, 0, fn {clock, track}, turn ->
      changes = AttributeValues.changes(track)
      now = AttributeValues.sample(track, Map.get(clocks, clock, 0))
      turn * length(changes) + Enum.find_index(changes, &(&1 == now))
    end)
  end

  defp now(steps, value, %{clocks: clocks, rain: rain, thunder: thunder}) do
    value =
      value
      |> moved(steps, steps.tracks, clocks)
      |> stormy(steps, "rain", Float32.round(rain - thunder))
      |> stormy(steps, "thunder", thunder)
      |> moved(steps, Map.get(steps, :added, []), clocks)

    AttributeValues.within(steps.about, value)
  end

  defp moved(value, steps, tracks, clocks) do
    Enum.reduce(tracks, value, fn {clock, track}, value ->
      change = AttributeValues.sample(track, Map.get(clocks, clock, 0))
      AttributeValues.apply_change(steps.type, value, change)
    end)
  end

  defp stormy(value, %{type: type, weather: weather}, kind, level) do
    case weather do
      %{^kind => change} when level > 0.0 ->
        AttributeValues.way(type, level, value, AttributeValues.apply_change(type, value, change))

      _ ->
        value
    end
  end

  @for_mobs [
    monsters_burn: "minecraft:gameplay/monsters_burn",
    piglins_zombify: "minecraft:gameplay/piglins_zombify",
    snow_golem_melts: "minecraft:gameplay/snow_golem_melts",
    bees_stay: "minecraft:gameplay/bees_stay_in_hive",
    cat_gift: "minecraft:gameplay/cat_waking_up_gift_chance",
    moon: "minecraft:visual/moon_phase",
    villager: "minecraft:gameplay/villager_activity",
    baby_villager: "minecraft:gameplay/baby_villager_activity",
    cloudy: "minecraft:visual/cloud_color",
    clouds: "minecraft:visual/cloud_height"
  ]

  @doc """
  What native mobs in `dimension` ask of where they are at `moment`: `everywhere/2` of each,
  the moon as how bright its phase is, the clouds' colour as whether it can be seen.
  """
  def for_mobs(dimension, moment) do
    Map.new(@for_mobs, fn {key, attribute} ->
      {value, others} = everywhere(dimension, attribute, moment)
      read = &for_mobs_value(key, &1)
      {key, {read.(value), for({biome, value} <- others, do: {biome, read.(value)})}}
    end)
  end

  defp for_mobs_value(:moon, phase), do: LocalDifficulty.moon_brightness(phase)
  defp for_mobs_value(:cloudy, {_, _, _, alpha}), do: alpha > 0.0

  defp for_mobs_value(key, "minecraft:" <> activity) when key in [:villager, :baby_villager],
    do: activity

  defp for_mobs_value(_key, value), do: value

  @doc "What block rules in `dimension` ask of where they work at `moment` (`for_mobs/2`)."
  def for_blocks(dimension, moment) do
    Map.new(
      [
        sun_angle: "minecraft:visual/sun_angle",
        eyeblossoms: "minecraft:gameplay/eyeblossom_open",
        creakings: "minecraft:gameplay/creaking_active",
        water_evaporates: "minecraft:gameplay/water_evaporates",
        fire_burnout: "minecraft:gameplay/increased_fire_burnout"
      ],
      fn {key, attribute} -> {key, everywhere(dimension, attribute, moment)} end
    )
    |> Map.put(:sky_darken, sky_darken(dimension, moment))
  end

  @doc """
  `Level.skyDarken` of `dimension` at `moment`: 15 less its sky light level.
  """
  def sky_darken(dimension, moment) do
    steps = here(dimension, "minecraft:gameplay/sky_light_level")
    level = now(steps, steps.base, moment)
    trunc(Float32.round(15.0 - level))
  end

  @doc "Whether lava flows in `dimension` as it does in the Nether."
  def fast_lava?(dimension), do: value(dimension, "minecraft:gameplay/fast_lava")

  @doc "Whether water boils away at `position` of `dimension`."
  def evaporates?(dimension, position),
    do: at(dimension, "minecraft:gameplay/water_evaporates", position)

  @doc """
  What a bed of block `name` (without namespace) does at `position` of `dimension`
  (`BedRule`): when one may sleep and set a respawn point (`:always`, `:when_dark` or
  `:never`), whether using or leaving it destroys it, and the text of a refusal or nil.
  """
  def bed_rule(name, dimension, position) do
    attribute = "minecraft:gameplay/#{Valimc.Data.SleepFacts.bed(name).rule}"
    rule = at(dimension, attribute, position)

    %{
      can_sleep: allowed(rule["can_sleep"]),
      can_set_spawn: allowed(rule["can_set_spawn"]),
      destroy_on_use: rule["destroy_on_use"] == true,
      destroy_on_leave: rule["destroy_on_leave"] == true,
      error: rule["error_message"] && Valimc.Text.from_json(rule["error_message"])
    }
  end

  defp allowed("always"), do: :always
  defp allowed("when_dark"), do: :when_dark
  defp allowed("never"), do: :never

  @doc "Whether respawn anchors work at `position` of `dimension`."
  def anchor_works?(dimension, position),
    do: at(dimension, "minecraft:gameplay/respawn_anchor_works", position)
end
