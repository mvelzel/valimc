defmodule Valimc.Protocol.RegistryFormats.Environment do
  @moduledoc """
  The forms of environment attributes (`EnvironmentAttributeMap`) and of what sets them:
  timelines and dimension types (VMC-008c3).

  An attribute has a value of its type, or a modifier with an argument of the kind that
  modifier takes of that type. The types, bounds and flags are generated
  (`Valimc.Data.Environment`).
  """
  import Valimc.Protocol.RegistryFormats.Reader
  alias Valimc.Data.{EntityTypes, Environment, Float32, NBT}
  alias Valimc.Protocol.RegistryFormats.Particle

  @logic ~w(and nand or nor xor xnor)
  @sums ~w(add subtract multiply)
  @modifiers %{
    "boolean" => @logic,
    "float" => ["alpha_blend", "minimum", "maximum" | @sums],
    "angle_degrees" => ["alpha_blend", "minimum", "maximum" | @sums],
    "integer" => ["minimum", "maximum" | @sums],
    "rgb_color" => ["alpha_blend", "blend_to_gray" | @sums],
    "argb_color" => ["alpha_blend", "blend_to_gray" | @sums],
    "ambient_particles" => ["append"],
    "mob_spawn_settings" => ["overlay"]
  }
  @known @modifiers |> Map.values() |> Enum.concat() |> Enum.concat(["override"]) |> Enum.uniq()

  @moons ~w(full_moon waning_gibbous third_quarter waning_crescent
            new_moon waxing_crescent first_quarter waxing_gibbous)
  @categories ~w(monster creature ambient axolotls underground_water_creature
                 water_creature water_ambient misc)
  @easings ["constant", "linear"] ++
             for(
               way <- ~w(in in_out out),
               curve <- ~w(back bounce circ cubic elastic expo quad quart quint sine),
               do: way <> "_" <> curve
             )

  # `DimensionType`: what a position's twelve bits of height reach.
  @tallest 4064
  @top 2031
  @bottom -2032

  # ## Attribute maps

  @doc "An attribute map; `:positional` ones only of those that differ from place to place."
  def attributes(json, which \\ :all) do
    {:compound, fields} =
      map =
      map(json, &attribute_name/1, fn _value -> nil end)
      |> with_values(json)

    fixed = for {name, _} <- fields, not Environment.attribute(name)["positional"], do: name

    if which == :positional and fixed != [],
      do: refuse("The following attributes cannot be positional: #{Enum.join(fixed, ", ")}"),
      else: map
  end

  defp with_values({:compound, _names}, json) do
    {:compound,
     Map.new(json, fn {key, value} ->
       {:string, name} = attribute_name(key)
       {name, entry(name, value)}
     end)}
  end

  defp attribute_name(json) do
    {:string, name} = tag = id(json)

    if Environment.attribute(name),
      do: tag,
      else: refuse("Unknown registry key in minecraft:environment_attribute: #{name}")
  end

  # A value alone, or what a modifier makes of the one before.
  defp entry(name, json) do
    with {:refused, reason} <- attempt(fn -> value(name, json) end),
         {:refused, other} <- attempt(fn -> modified(name, json) end) do
      refuse(if is_map(json) and is_map_key(json, "modifier"), do: other, else: reason)
    else
      {:ok, tag} -> tag
    end
  end

  defp modified(name, json) do
    modifier = modifier(name, json, :required)
    argument = take(json, [{"argument", :required, &argument(name, modifier, &1)}])["argument"]

    if modifier == "override",
      do: argument,
      else: {:compound, %{"modifier" => {:string, modifier}, "argument" => argument}}
  end

  defp modifier(name, json, need) do
    case take(json, [{"modifier", need, &one_of(&1, @known)}]) do
      %{"modifier" => {:string, "override"}} ->
        "override"

      %{"modifier" => {:string, modifier}} ->
        if modifier in Map.get(@modifiers, Environment.attribute(name)["type"], []),
          do: modifier,
          else: refuse("Unknown element id: #{modifier}")

      _ ->
        "override"
    end
  end

  defp argument(name, "override", json), do: value(name, json)

  defp argument(name, modifier, json) do
    case {Environment.attribute(name)["type"], modifier} do
      {"boolean", _} ->
        flag(json)

      {type, "alpha_blend"} when type in ~w(float angle_degrees) ->
        blended(json)

      {type, _} when type in ~w(float angle_degrees) ->
        float(json)

      {"integer", _} ->
        int(json)

      {_color, "blend_to_gray"} ->
        object(json, for(key <- ~w(brightness factor), do: {key, :required, &share/1}))

      {_color, "alpha_blend"} ->
        exact(json, 8)

      {"argb_color", "multiply"} ->
        exact(json, 8)

      {type, _} when type in ~w(rgb_color argb_color) ->
        exact(json, 6)

      {_, _} ->
        value(name, json)
    end
  end

  # `FloatWithAlpha`
  defp blended(json) when is_number(json), do: float(json)

  defp blended(json) do
    case take(json, [
           {"value", :required, &float/1},
           {"alpha", {:default, float(1)}, &share/1}
         ]) do
      %{"alpha" => _} = both -> {:compound, both}
      %{"value" => value} -> value
    end
  end

  defp share(json), do: float_in(json, 0.0, 1.0)

  # ## Values

  @doc "A value of the attribute `name` alone, as plain terms: `{:ok, value}` or `{:error, reason}`."
  def attribute_value(name, json) do
    case attempt(fn -> value(name, json) end) do
      {:ok, tag} -> {:ok, plain(tag)}
      {:refused, reason} -> {:error, reason}
    end
  end

  defp value(name, json) do
    facts = Environment.attribute(name)
    tag = of_type(facts["type"], json)

    # Vanilla keeps no float outside, and says so in Java's way.
    low = facts["min"] && Float32.round(facts["min"])
    high = facts["max"] && Float32.round(facts["max"])

    if (low != nil and number(tag) < low) or (high != nil and number(tag) > high),
      do: refuse("#{number(tag)} is not in range [#{low}; #{high || "Infinity"}]"),
      else: tag
  end

  defp of_type("boolean", json), do: flag(json)
  defp of_type("tri_state", json) when is_boolean(json), do: flag(json)

  defp of_type("tri_state", json) do
    case one_of(json, ~w(true false default)) do
      {:string, "true"} -> flag(true)
      {:string, "false"} -> flag(false)
      default -> default
    end
  end

  defp of_type(type, json) when type in ~w(float angle_degrees), do: float(json)
  defp of_type("integer", json), do: int(json)
  defp of_type("rgb_color", json), do: exact(json, 6)
  defp of_type("argb_color", json), do: exact(json, 8)
  defp of_type("moon_phase", json), do: one_of(json, @moons)

  defp of_type("activity", json) do
    {:string, name} = tag = id(json)

    if name in Environment.activities(),
      do: tag,
      else: refuse("Unknown registry key in minecraft:activity: #{name}")
  end

  defp of_type("bed_rule", json) do
    when? = &one_of(&1, ~w(always when_dark never))

    object(json, [
      {"can_sleep", :required, when?},
      {"can_set_spawn", :required, when?},
      {"destroy_on_use", {:default, {:byte, 0}}, &flag/1},
      {"destroy_on_leave", {:default, {:byte, 0}}, &flag/1},
      {"error_message", :optional, &text/1}
    ])
  end

  defp of_type("particle", json), do: Particle.read(json)

  defp of_type("ambient_particles", json) do
    list(
      json,
      &object(&1, [
        {"particle", :required, fn json -> Particle.read(json) end},
        {"probability", :required, fn json -> share(json) end}
      ])
    )
  end

  defp of_type("background_music", json),
    do: object(json, for(key <- ~w(default creative underwater), do: {key, :optional, &music/1}))

  defp of_type("ambient_sounds", json) do
    object(json, [
      {"loop", :optional, &sound/1},
      {"mood", :optional,
       &object(&1, [
         {"sound", :required, fn json -> sound(json) end},
         {"tick_delay", :required, fn json -> int(json) end},
         {"block_search_extent", :required, fn json -> int(json) end},
         {"offset", :required, fn json -> double(json) end}
       ])},
      {"additions", {:default, NBT.list([])},
       &compact(&1, fn json ->
         object(json, [
           {"sound", :required, fn json -> sound(json) end},
           {"tick_chance", :required, fn json -> double(json) end}
         ])
       end)}
    ])
  end

  defp of_type("mob_spawn_settings", json) do
    object(json, [
      {"spawns_by_category", :required,
       &map(&1, fn name -> one_of(name, @categories) end, fn json -> spawns(json) end)},
      {"spawn_costs", :required,
       &map(&1, fn name -> held(name, "minecraft:entity_type") end, fn json ->
         object(
           json,
           for(key <- ~w(energy_budget charge), do: {key, :required, fn n -> double(n) end})
         )
       end)}
    ])
  end

  defp music(json) do
    object(json, [
      {"sound", :required, &sound/1},
      {"min_delay", :required, &natural/1},
      {"max_delay", :required, &natural/1},
      {"replace_current_music", {:default, {:byte, 0}}, &flag/1}
    ])
  end

  # Vanilla logs an entry it cannot read and goes on without it.
  defp spawns(json) when is_list(json) do
    fields = [{"type", :required, &spawned/1}, {"count", :required, &int_provider/1}]

    json
    |> Enum.filter(&match?({:ok, _}, attempt(fn -> weighted([&1], fields) end)))
    |> weighted(fields)
  end

  defp spawns(json), do: list(json, & &1)

  # `SpawnerData`: what is no mob becomes a pig.
  defp spawned(json) do
    {:string, name} = tag = held(json, "minecraft:entity_type")
    if EntityTypes.fetch(name).category == :misc, do: {:string, "minecraft:pig"}, else: tag
  end

  # ## Colours: `#rrggbb`, a number, or each part from 0 to 1

  @doc "`ExtraCodecs.STRING_RGB_VEC3_COLOR`"
  def rgb(json), do: json |> colour(6) |> shown_as(6)

  # An attribute's: rules read the parts as they are, only clients are told of a colour in
  # whole 255ths (`told/1`).
  defp exact(json, digits) when is_list(json),
    do: json |> fixed(div(digits, 2), &float/1) |> NBT.list()

  defp exact(json, digits), do: json |> colour(digits) |> shown_as(digits)

  defp told({:compound, fields}),
    do: {:compound, Map.new(fields, fn {key, tag} -> {key, told(tag)} end)}

  defp told({:list, {:float, parts}} = list) do
    digits = 2 * length(parts)
    list |> plain() |> colour(digits) |> shown_as(digits)
  end

  defp told({:list, _} = list), do: list |> NBT.items() |> Enum.map(&told/1) |> NBT.list()
  defp told(tag), do: tag

  defp shown_as(colour, digits) do
    hex = colour |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(digits, "0")
    {:string, "#" <> hex}
  end

  defp colour("#" <> hex = json, digits) do
    with true <- byte_size(hex) == digits and hex =~ ~r/^[0-9a-fA-F]+$/,
         {colour, ""} <- Integer.parse(hex, 16),
         do: colour,
         else: (_ -> refuse("Hex color is wrong size, expected #{digits} digits: #{json}"))
  end

  defp colour(json, digits) when is_list(json) do
    parts = json |> fixed(div(digits, 2), &float/1) |> Enum.map(&number/1)
    # Red, green and blue, and then how solid, which comes first in the number.
    parts = if digits == 8, do: [List.last(parts) | Enum.drop(parts, -1)], else: parts
    bytes = for part <- parts, into: <<>>, do: <<floor(part * 255.0)::8>>
    :binary.decode_unsigned(bytes)
  end

  defp colour(json, digits) when is_number(json) do
    {:int, colour} = int(json)
    Bitwise.band(colour, if(digits == 6, do: 0xFFFFFF, else: 0xFFFFFFFF))
  end

  defp colour(json, _digits), do: refuse("Hex color must begin with #: #{inspect(json)}")

  # ## Timelines

  @doc "`Timeline.DIRECT_CODEC`"
  def timeline(json) do
    timeline =
      take(json, [
        {"clock", :required, &held(&1, "minecraft:world_clock")},
        {"period_ticks", :optional, &positive/1},
        {"tracks", {:default, {:compound, %{}}}, &tracks/1},
        {"time_markers", {:default, {:compound, %{}}},
         &map(&1, fn id -> id(id) end, fn json -> mark(json) end)}
      ])

    with {:int, period} <- timeline["period_ticks"], do: periodic(timeline, period)
    {:compound, timeline}
  end

  defp tracks(json) do
    {:compound, _} = map(json, &attribute_name/1, fn _track -> nil end)

    {:compound,
     Map.new(json, fn {key, track} ->
       {:string, name} = attribute_name(key)
       {name, track(name, track)}
     end)}
  end

  defp track(name, json) do
    modifier = modifier(name, json, :optional)

    track =
      take(json, [
        {"keyframes", :required, &keyframes(&1, name, modifier)},
        {"ease", {:default, {:string, "linear"}}, &easing/1}
      ])

    {:compound,
     if(modifier == "override", do: track, else: Map.put(track, "modifier", {:string, modifier}))}
  end

  defp keyframes(json, name, modifier) do
    frames =
      list(
        json,
        &object(&1, [
          {"ticks", :required, fn json -> natural(json) end},
          {"value", :required, fn json -> argument(name, modifier, json) end}
        ])
      )

    ticks = for frame <- plain(frames), do: frame["ticks"]

    cond do
      ticks == [] -> refuse("Keyframes must not be empty")
      ticks != Enum.sort(ticks) -> refuse("Keyframes must be ordered by ticks field")
      crowded = crowded(ticks) -> refuse("More than 2 keyframes on same tick: #{crowded}")
      true -> frames
    end
  end

  # Vanilla counts from the last one's tick, so that all of them on one tick are three with two.
  defp crowded([_]), do: nil

  defp crowded(ticks) do
    Enum.reduce_while(ticks, {0, List.last(ticks)}, fn
      tick, {2, tick} -> {:halt, tick}
      tick, {count, tick} -> {:cont, {count + 1, tick}}
      tick, _ -> {:cont, {0, tick}}
    end)
    |> then(&if is_integer(&1), do: &1)
  end

  defp easing(json) when is_binary(json), do: one_of(json, @easings)

  defp easing(json) do
    object(json, [
      {"cubic_bezier", :required,
       fn json ->
         [x1, _y1, x2, _y2] = points = fixed(json, 4, &float/1)

         for {name, x} <- [{"x1", x1}, {"x2", x2}],
             number(x) < 0 or number(x) > 1,
             do: refuse("#{name} must be in range [0; 1]")

         NBT.list(points)
       end}
    ])
  end

  defp mark(json) when is_number(json), do: natural(json)

  defp mark(json) do
    case take(json, [
           {"ticks", :required, &natural/1},
           {"show_in_commands", {:default, {:byte, 0}}, &flag/1}
         ]) do
      %{"show_in_commands" => _} = both -> {:compound, both}
      %{"ticks" => ticks} -> ticks
    end
  end

  defp periodic(timeline, period) do
    marks = plain(timeline["time_markers"] || {:compound, %{}})

    for {name, mark} <- marks,
        ticks = if(is_map(mark), do: mark["ticks"], else: mark),
        ticks >= period,
        do: refuse("Time Marker #{name} must be in range [0; #{period})")

    for {_name, track} <- plain(timeline["tracks"] || {:compound, %{}}),
        %{"ticks" => ticks} <- track["keyframes"],
        ticks > period,
        do: refuse("Keyframe at tick #{ticks} must be in range [0; #{period}]")
  end

  # ## Dimension types

  @doc "`DimensionType.DIRECT_CODEC`"
  def dimension_type(json) do
    type =
      take(json, [
        {"has_fixed_time", {:default, {:byte, 0}}, &flag/1},
        {"has_skylight", :required, &flag/1},
        {"has_ceiling", :required, &flag/1},
        {"has_ender_dragon_fight", :required, &flag/1},
        {"coordinate_scale", :required, &double_in(&1, number(float(1.0e-5)), 3.0e7)},
        {"min_y", :required, &int(&1, @bottom..@top)},
        {"height", :required, &int(&1, 16..@tallest)},
        {"logical_height", :required, &int(&1, 0..@tallest)},
        {"infiniburn", :required, &holders(&1, "minecraft:block")},
        {"ambient_light", :required, &float/1},
        {"monster_spawn_light_level", :required, &int_provider(&1, 0, 15)},
        {"monster_spawn_block_light_limit", :required, &int(&1, 0..15)},
        {"skybox", {:default, {:string, "overworld"}}, &one_of(&1, ~w(none overworld end))},
        {"cardinal_light", {:default, {:string, "default"}}, &one_of(&1, ~w(default nether))},
        {"attributes", {:default, {:compound, %{}}}, &attributes/1},
        {"timelines", {:default, NBT.list([])}, &holders(&1, "minecraft:timeline")},
        {"default_clock", :optional, &held(&1, "minecraft:world_clock")}
      ])

    [{:int, low}, {:int, height}, {:int, logical}] =
      Enum.map(~w(min_y height logical_height), &type[&1])

    cond do
      low + height > @top + 1 -> refuse("min_y + height cannot be higher than: #{@top + 1}")
      logical > height -> refuse("logical_height cannot be higher than height")
      rem(height, 16) != 0 -> refuse("height has to be multiple of 16")
      rem(low, 16) != 0 -> refuse("min_y has to be a multiple of 16")
      true -> {:compound, type}
    end
  end

  # ## For clients

  @doc "What clients are told of `fields`: attributes and tracks that they work out too."
  def synced(fields, key) do
    with %{^key => {:compound, all}} <- fields do
      synced =
        for {name, tag} <- all, about = Environment.attribute(name), about["synced"], into: %{} do
          {name, if(about["type"] in ~w(rgb_color argb_color), do: told(tag), else: tag)}
        end

      # A timeline without tracks says nothing of them; attributes are left out before.
      if synced == %{} and key == "tracks",
        do: Map.delete(fields, key),
        else: %{fields | key => {:compound, synced}}
    end
  end
end
