defmodule Valimc.Data.EnvironmentAttributes do
  @moduledoc """
  What the world is like at a place and time (`EnvironmentAttributeSystem`,
  VMC-060b2): each attribute's default, changed by the dimension, then by the biome,
  then by the dimension's timelines and last by the weather. The facts are
  vanilla's (`EnvironmentAttributeOracle`); a data pack's are not read.

  A value is a float (rounded to 32 bits at every step, as Java does), a colour
  `{r, g, b}` or `{a color, alpha}` as `{r, g, b, a}`, a boolean, or what vanilla writes for
  it, in the form `written/2` gives.
  """
  use Valimc.Data.Facts, "registry/environment_attributes.json"
  import Valimc.Data.Float32, only: [round: 1]
  import Kernel, except: [round: 1]

  @floats ~w(float angle_degrees)
  @colors ~w(rgb_color argb_color)
  # Whose values between two keyframes lie between them.
  @between @floats ++ @colors
  # Fields left out when they are false, and those that hold a name.
  @flags ~w(destroy_on_use destroy_on_leave replace_current_music)
  @names ~w(sound sound_id loop type particle)

  @attributes @facts["attributes"]
  @timelines @facts["timelines"]

  @doc "The attribute `name`'s facts (`type`, `default`, `range`, `positional`), or nil."
  def fetch(name), do: @attributes[name]

  @doc "Whether `name` is a number."
  def number?(name), do: match?(%{"type" => type} when type in @floats, @attributes[name])

  @doc """
  The value of attribute `name` in `dimension` where the biome is `biome` (nil for
  none in question) at `time` of the overworld's clock, under the rain and thunder
  `{rain, thunder}`.
  """
  def value(name, dimension, biome, time, {rain, thunder}) do
    %{"type" => type} = attribute = Map.fetch!(@attributes, name)
    world = @facts["dimensions"][dimension] || @facts["dimensions"]["minecraft:overworld"]

    written(type, attribute["default"])
    |> changed(type, world["attributes"][name])
    |> changed(type, biome && @facts["biomes"][biome][name])
    |> timed(type, name, world["timelines"], time)
    |> weathered(type, name, world["weather"] && {rain, thunder})
    |> within(attribute["range"])
  end

  @doc "The value of `type` that vanilla writes as `json`, or nil when it is none."
  def written(type, number) when type in @floats and is_number(number), do: round(number * 1.0)

  def written("rgb_color", json) do
    with {r, g, b, _} <- color(json, 6), do: {r, g, b}
  end

  def written("argb_color", json), do: color(json, 8)
  def written("boolean", flag) when is_boolean(flag), do: flag
  def written("tri_state", state) when state in [true, false], do: state
  def written("tri_state", state) when state in ~w(true false), do: state == "true"
  def written("tri_state", "default"), do: "default"
  def written(type, _json) when type in ["boolean", "tri_state" | @floats], do: nil
  def written("activity", "" <> name), do: namespaced(name)
  def written("moon_phase", json), do: json
  def written(_type, json), do: settled(json)

  # What a biome, a dimension or a weather makes of it: a value, or a change.
  defp changed(value, _type, nil), do: value

  defp changed(value, type, %{"modifier" => modifier, "argument" => argument}),
    do: apply_to(modifier, value, argument(modifier, type, argument))

  defp changed(_value, type, json), do: written(type, json)

  defp timed(value, type, name, timelines, time) do
    Enum.reduce(timelines, value, fn id, value ->
      timeline = @timelines[id]

      case timeline["tracks"][name] do
        nil ->
          value

        track ->
          modifier = Map.get(track, "modifier", "override")
          apply_to(modifier, value, sample(track, modifier, type, timeline["period_ticks"], time))
      end
    end)
  end

  # `WeatherAttributes`: rain counts for what thunder leaves of it.
  defp weathered(value, _type, _name, weather) when weather in [nil, false], do: value

  defp weathered(value, type, name, {rain, thunder}) do
    value
    |> towards(type, @facts["rain"][name], round(rain - thunder))
    |> towards(type, @facts["thunder"][name], thunder)
  end

  defp towards(value, _type, change, level) when change == nil or level <= 0.0, do: value

  defp towards(value, type, change, level) do
    changed = changed(value, type, change)
    if type in @between, do: lerp(level, value, changed), else: changed
  end

  defp within(value, [least, most]) do
    value = if least && value < least, do: round(least * 1.0), else: value
    if most && value > most, do: round(most * 1.0), else: value
  end

  defp within(value, nil), do: value

  # ## Changes (`AttributeModifier`)

  defp argument("override", type, json), do: written(type, json)
  defp argument("alpha_blend", type, json) when type in @colors, do: color(json, 8)

  defp argument("alpha_blend", _type, %{"value" => value} = json),
    do: {round(value * 1.0), round(Map.get(json, "alpha", 1.0) * 1.0)}

  defp argument("alpha_blend", _type, value), do: {round(value * 1.0), 1.0}

  defp argument("blend_to_gray", _type, %{"brightness" => brightness, "factor" => factor}),
    do: {round(brightness * 1.0), round(factor * 1.0)}

  # Only multiplying changes how much a colour covers.
  defp argument("multiply", "argb_color", json), do: color(json, 8)
  defp argument(_modifier, type, json) when type in @colors, do: written("rgb_color", json)
  defp argument(_modifier, type, json), do: written(type, json)

  defp apply_to("override", _value, argument), do: argument
  defp apply_to("append", list, more), do: list ++ more
  defp apply_to("and", value, argument), do: value and argument
  defp apply_to("nand", value, argument), do: not (value and argument)
  defp apply_to("or", value, argument), do: value or argument
  defp apply_to("nor", value, argument), do: not (value or argument)
  defp apply_to("xor", value, argument), do: value != argument
  defp apply_to("xnor", value, argument), do: value == argument

  defp apply_to("alpha_blend", value, {to, alpha}) when is_float(value),
    do: lerp(alpha, value, to)

  defp apply_to("alpha_blend", {_, _, _} = value, {r, g, b, alpha}),
    do: lerp(alpha, value, {r, g, b})

  defp apply_to("alpha_blend", value, {_, _, _, +0.0}), do: value
  defp apply_to("alpha_blend", _value, {_, _, _, 1.0} = over), do: over

  defp apply_to("alpha_blend", {r, g, b, under}, {r2, g2, b2, over}) do
    alpha = round(over + round(under * round(1.0 - over)))

    # `ARGB.alphaBlendChannel`
    blend = fn from, to ->
      round(round(round(to * over) + round(from * round(alpha - over))) / alpha)
    end

    {blend.(r, r2), blend.(g, g2), blend.(b, b2), alpha}
  end

  defp apply_to("blend_to_gray", value, {brightness, factor}) do
    [r, g, b | rest] = Tuple.to_list(value)
    gray = round(round(round(r * round(0.3)) + round(g * round(0.59))) + round(b * round(0.11)))
    gray = round(gray * brightness) |> max(0.0) |> min(1.0)
    lerp(factor, value, List.to_tuple([gray, gray, gray | rest]))
  end

  defp apply_to(operation, value, argument) when is_float(value),
    do: number(operation, value, argument)

  defp apply_to("multiply", value, argument), do: each(value, argument, &round(&1 * &2))
  defp apply_to("add", value, argument), do: each(value, argument, &min(round(&1 + &2), 1.0))
  defp apply_to("subtract", value, argument), do: each(value, argument, &max(round(&1 - &2), 0.0))

  defp number("add", a, b), do: round(a + b)
  defp number("subtract", a, b), do: round(a - b)
  defp number("multiply", a, b), do: round(a * b)
  defp number("minimum", a, b), do: min(a, b)
  defp number("maximum", a, b), do: max(a, b)

  # Each part of a colour; the one without an alpha leaves the other's.
  defp each(value, argument, fun) do
    {ours, theirs} = {Tuple.to_list(value), Tuple.to_list(argument)}
    {now, kept} = Enum.split(ours, length(theirs))
    List.to_tuple(Enum.zip_with(now, theirs, fun) ++ kept)
  end

  defp lerp(alpha, from, to) when is_float(from),
    do: round(from + round(alpha * round(to - from)))

  defp lerp(alpha, from, to), do: each(from, to, &lerp(alpha, &1, &2))

  # ## Timelines (`KeyframeTrackSampler`)

  defp sample(%{"keyframes" => frames} = track, modifier, type, period, time) do
    frames = for %{"ticks" => at, "value" => value} <- frames, do: {at, value}
    time = if period, do: Integer.mod(time, period), else: time

    {{from, before}, {to, next}} =
      segment(frames, period) |> Enum.find(fn {_, {to, _}} -> time < to end) || last(frames)

    read = &argument(modifier, type, &1)

    cond do
      time <= from ->
        read.(before)

      time >= to ->
        read.(next)

      # A boolean, a name and a rule hold until the next.
      type not in @between ->
        read.(before)

      true ->
        alpha = round(round((time - from) * 1.0) / (to - from))
        lerp(ease(Map.get(track, "ease", "linear"), alpha), read.(before), read.(next))
    end
  end

  defp segment([_] = _frames, _period), do: []

  defp segment([{first, start} | rest] = frames, period) do
    {last, stop} = List.last(frames)
    between = Enum.zip(frames, rest)

    if period,
      do:
        [{{last - period, stop}, {first, start}} | between] ++
          [{{last, stop}, {first + period, start}}],
      else: between
  end

  defp last(frames) do
    frame = List.last(frames)
    {frame, frame}
  end

  # `EasingType`: those vanilla's timelines have.
  defp ease("constant", _alpha), do: 0.0
  defp ease("linear", alpha), do: alpha

  defp ease(%{"cubic_bezier" => [x1, y1, x2, y2]}, alpha) do
    y1 |> curve(y2) |> on_curve(solve(curve(x1, x2), alpha, alpha, 4))
  end

  defp curve(from, to) do
    {from, to} = {round(from), round(to)}
    three = round(3.0 * to)

    {round(round(round(3.0 * from) - three) + 1.0), round(round(-6.0 * from) + three),
     round(3.0 * from)}
  end

  defp on_curve({a, b, c}, t), do: round(round(round(round(round(a * t) + b) * t) + c) * t)

  defp solve(curve, x, t, 0), do: bisect(curve, x, t, 0.0, 1.0)

  defp solve({a, b, c} = curve, x, t, left) do
    error = round(on_curve(curve, t) - x)
    slope = round(round(round(round(round(3.0 * a) * t) + round(2.0 * b)) * t) + c)

    cond do
      abs(error) < round(1.0e-5) ->
        t

      slope < round(1.0e-5) ->
        bisect(curve, x, t, 0.0, 1.0)

      true ->
        solve(curve, x, round(t - (round(error / slope) |> max(-0.25) |> min(0.25))), left - 1)
    end
  end

  defp bisect(curve, x, t, low, high) do
    error = round(on_curve(curve, t) - x)

    cond do
      low >= high or abs(error) < round(1.0e-5) -> t
      error < 0.0 -> bisect(curve, x, round(round(high + t) / 2.0), t, high)
      true -> bisect(curve, x, round(round(t + low) / 2.0), low, t)
    end
  end

  # ## Written values

  # `#rrggbb` or `#aarrggbb`, a number of those bits, or its parts.
  defp color("#" <> hex, digits) when byte_size(hex) == digits do
    case Integer.parse(hex, 16) do
      {bits, ""} -> color(bits, digits)
      _ -> nil
    end
  end

  defp color(bits, digits) when is_integer(bits) do
    <<a, r, g, b>> = <<bits::32>>
    {part(r), part(g), part(b), if(digits == 8, do: part(a), else: 1.0)}
  end

  defp color(parts, digits) when is_list(parts) and length(parts) * 2 == digits do
    if Enum.all?(parts, &is_number/1) do
      [r, g, b | alpha] = Enum.map(parts, &round(&1 * 1.0))
      {r, g, b, List.first(alpha, 1.0)}
    end
  end

  defp color(_json, _digits), do: nil

  defp part(byte), do: round(byte / 255.0)

  # The same value written in two ways: a field that is false may be left out, a
  # name has its namespace, and a number is what it counts.
  defp settled(%{} = fields) do
    for {key, value} <- fields, not (key in @flags and value in [false, 0]), into: %{} do
      {key, if(key in @names and is_binary(value), do: namespaced(value), else: settled(value))}
    end
  end

  defp settled(list) when is_list(list), do: Enum.map(list, &settled/1)
  defp settled(number) when is_number(number), do: round(number * 1.0)
  defp settled(value), do: value

  defp namespaced(name), do: if(name =~ ":", do: name, else: "minecraft:" <> name)
end
