defmodule Valimc.Data.AttributeValues do
  @moduledoc """
  The values of environment attributes and what changes them (VMC-053r8): modifiers
  (`AttributeModifier`), the ways from one value to another (`LerpFunction`) and a
  timeline's keyframes (`KeyframeTrackSampler`), in Java's float arithmetic.

  Values are as files have them (`Valimc.Data.Environment`), but for floats, which are
  rounded, and colours: `{red, green, blue}`, with how solid it is behind them where the
  type says so, each from 0 to 1.
  """
  import Valimc.Data.Float32, only: [round: 1]
  import Kernel, except: [round: 1]
  alias Valimc.Data.Environment
  alias Valimc.Native

  @floats ~w(float angle_degrees)
  @colours ~w(rgb_color argb_color)
  @linear @floats ++ @colours ++ ~w(integer ambient_particles)

  @type change :: {modifier :: String.t(), argument :: term()}

  @doc "A value of `type` out of a file's."
  def read(type, value) when type in @floats, do: round(value * 1.0)

  def read(type, "#" <> hex) when type in @colours do
    channels = for <<channel::8 <- Base.decode16!(hex, case: :lower)>>, do: round(channel / 255)
    [blue, green, red | solid] = Enum.reverse(channels)
    List.to_tuple([red, green, blue | solid])
  end

  def read(type, parts) when type in @colours,
    do: parts |> Enum.map(&round(&1 * 1.0)) |> List.to_tuple()

  def read("ambient_particles", value),
    do: for(%{"probability" => p} = one <- value, do: %{one | "probability" => round(p * 1.0)})

  def read(_type, value), do: value

  @doc "What an entry of an attribute map does, a value alone or a modifier with its argument."
  def change(type, %{"modifier" => modifier, "argument" => argument}),
    do: {modifier, argument(type, modifier, argument)}

  def change(type, value), do: {"override", read(type, value)}

  defp argument(type, "alpha_blend", argument) when type in @floats do
    case argument do
      %{"value" => value} = both -> {round(value * 1.0), round((both["alpha"] || 1) * 1.0)}
      value -> {round(value * 1.0), 1.0}
    end
  end

  defp argument(_type, "blend_to_gray", %{"brightness" => brightness, "factor" => factor}),
    do: {round(brightness * 1.0), round(factor * 1.0)}

  defp argument(type, _modifier, argument), do: read(type, argument)

  @doc "`AttributeModifier.apply`."
  def apply_change(_type, _value, {"override", argument}), do: argument

  def apply_change("boolean", value, {modifier, argument}) do
    case modifier do
      "and" -> argument and value
      "nand" -> not (argument and value)
      "or" -> argument or value
      "nor" -> not (argument or value)
      "xor" -> argument != value
      "xnor" -> argument == value
    end
  end

  def apply_change(type, value, {modifier, argument}) when type in @floats do
    case modifier do
      "alpha_blend" ->
        {to, alpha} = argument
        lerp(alpha, value, to)

      "add" ->
        round(value + argument)

      "subtract" ->
        round(value - argument)

      "multiply" ->
        round(value * argument)

      "minimum" ->
        min(value, argument)

      "maximum" ->
        max(value, argument)
    end
  end

  def apply_change("integer", value, {modifier, argument}) do
    case modifier do
      "add" -> int(value + argument)
      "subtract" -> int(value - argument)
      "multiply" -> int(value * argument)
      "minimum" -> min(value, argument)
      "maximum" -> max(value, argument)
    end
  end

  def apply_change(type, value, {modifier, argument}) when type in @colours do
    case modifier do
      "alpha_blend" ->
        blend(value, argument)

      "add" ->
        shades(value, argument, &min(round(&1 + &2), 1.0))

      "subtract" ->
        shades(value, argument, &max(round(&1 - &2), 0.0))

      "multiply" ->
        shades(value, argument, &round(&1 * &2))

      "blend_to_gray" ->
        {brightness, factor} = argument
        [red, green, blue | _] = Tuple.to_list(value)
        [r, g, b] = Enum.map([0.3, 0.59, 0.11], &round/1)

        gray =
          round(round(round(red * r) + round(green * g)) + round(blue * b))
          |> then(&round(&1 * brightness))

        way(type, factor, value, shades(value, {gray, gray, gray}, fn _, gray -> gray end))
    end
  end

  def apply_change("ambient_particles", value, {"append", argument}), do: value ++ argument

  # `MobSpawnSettingsModifier.overlay`: each kind of mobs and each cost by the last to say.
  def apply_change("mob_spawn_settings", first, {"overlay", second}) do
    Map.new(~w(spawns_by_category spawn_costs), fn key ->
      {key, Map.merge(first[key] || %{}, second[key] || %{})}
    end)
  end

  # How solid the first is stays unless `argument` has a fourth part too.
  defp shades(value, argument, change) do
    {values, arguments} = {Tuple.to_list(value), Tuple.to_list(argument)}
    changed = Enum.zip_with(values, arguments, change)
    List.to_tuple(changed ++ Enum.drop(values, length(changed)))
  end

  # `ARGB.alphaBlend`
  defp blend(value, {_, _, _, +0.0}), do: value
  defp blend({_, _, _, _}, {_, _, _, 1.0} = argument), do: argument

  defp blend({_, _, _} = value, {red, green, blue, solid}),
    do: way("rgb_color", solid, value, {red, green, blue})

  defp blend({r, g, b, below}, {red, green, blue, solid}) do
    whole = round(solid + round(below * round(1.0 - solid)))

    part = fn under, over ->
      round(round(round(over * solid) + round(under * round(whole - solid))) / whole)
    end

    {part.(r, red), part.(g, green), part.(b, blue), whole}
  end

  @doc "`EnvironmentAttribute.sanitizeValue`."
  def within(%{"type" => type} = facts, value) when type in @floats do
    value = if facts["min"], do: max(value, round(facts["min"] * 1.0)), else: value
    if facts["max"], do: min(value, round(facts["max"] * 1.0)), else: value
  end

  def within(_facts, value), do: value

  # ## Ways

  @doc """
  The value `alpha` of the way from one of `type` to another where a state changes
  (`stateChangeLerp`): what has no between is there at once.
  """
  def way(type, alpha, from, to) when type in @linear, do: between(type, alpha, from, to)
  def way(_type, _alpha, _from, to), do: to

  defp between("integer", alpha, from, to), do: from + floor(round(alpha * (to - from)))

  defp between(type, alpha, from, to) when type in @floats, do: lerp(alpha, from, to)

  defp between(type, alpha, from, to) when type in @colours do
    Enum.zip_with(Tuple.to_list(from), Tuple.to_list(to), &lerp(alpha, &1, &2))
    |> List.to_tuple()
  end

  defp between("ambient_particles", alpha, from, to) do
    fade = fn list, by ->
      for one <- list, do: %{one | "probability" => round(one["probability"] * by)}
    end

    cond do
      alpha == 0.0 -> from
      alpha == 1.0 -> to
      true -> fade.(from, round(1.0 - alpha)) ++ fade.(to, alpha)
    end
  end

  # What a modifier's argument is between two keyframes.
  defp moved(type, modifier, alpha, {a, b}, {c, d})
       when (type in @floats and modifier == "alpha_blend") or modifier == "blend_to_gray",
       do: {lerp(alpha, a, c), lerp(alpha, b, d)}

  defp moved(type, _modifier, alpha, from, to) when type in @linear,
    do: between(type, alpha, from, to)

  defp moved(_type, _modifier, alpha, from, to), do: if(alpha >= 1.0, do: to, else: from)

  # `Mth.lerp`
  defp lerp(alpha, from, to), do: round(from + round(alpha * round(to - from)))

  defp int(value) do
    <<wrapped::signed-32>> = <<value::32>>
    wrapped
  end

  # ## Keyframes

  @doc """
  A timeline's track of an attribute of `type` as `sample/2` takes it: the changes it
  makes and when.
  """
  def track(type, %{"keyframes" => frames} = track, period) do
    modifier = track["modifier"] || "override"

    frames =
      for %{"ticks" => ticks, "value" => value} <- frames,
          do: {ticks, argument(type, modifier, value)}

    %{
      type: type,
      modifier: modifier,
      period: period,
      ease: ease(track["ease"]),
      segments: segments(frames, period)
    }
  end

  defp ease(nil), do: {"linear", []}
  defp ease(name) when is_binary(name), do: {name, []}
  defp ease(%{"cubic_bezier" => points}), do: {"cubic_bezier", Enum.map(points, &(&1 * 1.0))}

  # `{from, value, to, value}`
  defp segments([{_, value}], _period), do: [{0, value, 0, value}]

  defp segments(frames, period) do
    inner = Enum.zip_with(frames, tl(frames), fn {a, x}, {b, y} -> {a, x, b, y} end)

    if period do
      {first, start} = hd(frames)
      {last, finish} = List.last(frames)
      [{last - period, finish, first, start}] ++ inner ++ [{last, finish, first + period, start}]
    else
      inner
    end
  end

  @doc "What a track changes at `ticks` of its clock."
  @spec sample(map(), integer()) :: change()
  def sample(%{type: type, modifier: modifier, segments: segments} = track, ticks) do
    at = if track.period, do: Integer.mod(ticks, track.period), else: ticks
    {from, start, to, finish} = Enum.find(segments, List.last(segments), &(at < elem(&1, 2)))

    argument =
      cond do
        at <= from ->
          start

        at >= to ->
          finish

        true ->
          alpha = round(round((at - from) * 1.0) / round((to - from) * 1.0))
          moved(type, modifier, eased(track.ease, alpha), start, finish)
      end

    {modifier, argument}
  end

  @doc "Every change a track of a type without anything in between makes."
  @spec changes(map()) :: [change()]
  def changes(%{modifier: modifier, segments: segments}) do
    for({_, start, _, finish} <- segments, argument <- [start, finish], do: argument)
    |> Enum.uniq()
    |> Enum.map(&{modifier, &1})
  end

  defp eased({"constant", _}, _alpha), do: 0.0
  defp eased({"linear", _}, alpha), do: alpha

  defp eased({name, points}, alpha) do
    {:ok, eased} = Native.ease(name, points, alpha)
    eased
  end

  # ## Attributes

  @doc "An attribute's type and its value before anything changes it."
  def start(name) do
    %{"type" => type, "default" => default} = Environment.attribute(name)
    {type, read(type, default)}
  end

  @doc "The value of `attribute` where only `attributes`, a biome's or a type's, change it."
  def alone(attribute, attributes) do
    steps = steps(attribute, %{"attributes" => attributes}, [], [], %{})
    within(steps.about, steps.base)
  end

  @doc "The tracks `timelines` move `attribute` by, each with its clock."
  def tracks(attribute, timelines) do
    {type, _} = start(attribute)

    for %{"tracks" => %{^attribute => track}} = timeline <- timelines,
        do: {timeline["clock"], track(type, track, timeline["period_ticks"])}
  end

  @doc """
  What changes `attribute` one after another where the dimension's type is `dimension`:
  the value without a biome (`base`), where one of `biomes` (`[{id, entry}]`) changes it
  (`biomes`), the tracks of `timelines` with their clocks, and what `weather` makes of it.
  """
  def steps(attribute, dimension, biomes, timelines, weather) do
    {type, start} = start(attribute)

    changed = fn value, attributes ->
      case attributes do
        %{^attribute => entry} -> apply_change(type, value, change(type, entry))
        _ -> value
      end
    end

    base = changed.(start, dimension["attributes"] || %{})

    %{
      type: type,
      about: Environment.attribute(attribute),
      base: base,
      biomes: Map.new(biomes, fn {id, entry} -> {id, changed.(base, %{attribute => entry})} end),
      tracks: tracks(attribute, timelines),
      weather:
        for(
          kind <- ~w(rain thunder),
          %{^attribute => entry} <- [weather[kind]],
          into: %{},
          do: {kind, change(type, entry)}
        )
    }
  end
end
