defmodule Valimc.Protocol.RegistryFormats.Reader do
  @moduledoc """
  Reads the JSON of a registry's element as vanilla's codecs do and gives the tag
  they would write of it: names whole, defaults left out, numbers in their own type.

  What a codec refuses throws `{:refused, reason}`, the reason in vanilla's words.
  """
  alias Valimc.Data.{BuiltinRegistries, Float32, NBT, Tags}
  alias Valimc.Protocol.{ItemTypes, Registries}
  alias Valimc.Text
  alias Valimc.Text.{Codec, Identifier}

  @most 2_147_483_647
  @largest 3.4028234663852886e38

  def refuse(reason), do: throw({:refused, reason})

  @doc "`{:ok, value}` of `read`, or `{:refused, reason}`."
  def attempt(read) do
    {:ok, read.()}
  catch
    {:refused, _} = refused -> refused
  end

  @doc """
  An object's fields: `kinds` is a list of `{key, need, read}`, the need being
  `:required`, `:optional`, `{:default, tag}`, which is left out when it is that, or
  `{:always, tag}`, which is written also then.
  """
  def object(json, kinds), do: {:compound, take(json, kinds)}

  def take(json, kinds) when is_map(json) do
    for {key, need, read} <- kinds, value = field(json, key, need, read), into: %{} do
      {key, value}
    end
  end

  def take(json, _kinds), do: refuse("Not a JSON object: #{shown(json)}")

  defp field(json, key, need, read) do
    case {json[key], need} do
      {nil, :required} -> refuse("No key #{key} in MapLike[#{shown(json)}]")
      {nil, {:always, tag}} -> tag
      {nil, _} -> nil
      {value, {:default, default}} -> with ^default <- read.(value), do: nil
      {value, _} -> read.(value)
    end
  end

  @doc "The type a dispatching codec goes by, without `minecraft:`."
  def type(json, key \\ "type") do
    case take(json, [{key, :required, &id/1}])[key] do
      {:string, "minecraft:" <> name} -> name
      {:string, name} -> name
    end
  end

  def typed(type, fields),
    do: {:compound, Map.put(fields, "type", {:string, "minecraft:" <> type})}

  def list(json, read) when is_list(json), do: json |> Enum.map(read) |> NBT.list()
  def list(json, _read), do: refuse("Not a json array: #{shown(json)}")

  @doc "As `list/2`, without what `read` refuses (a `promotePartial` of vanilla's)."
  def some(json, read) when is_list(json) do
    NBT.list(for one <- json, {:ok, tag} <- [attempt(fn -> read.(one) end)], do: tag)
  end

  def some(json, read), do: list(json, read)

  @doc "What `read` gives of each of a list's `count` parts."
  def fixed(json, count, read) when is_list(json) do
    if length(json) == count,
      do: Enum.map(json, read),
      else: refuse("Input is not a list of #{count} elements")
  end

  def fixed(json, _count, _read), do: refuse("Not a list: #{shown(json)}")

  @doc """
  A `WeightedList` that may not be empty: `{data, weight}`; or, of `kinds`, one that may
  and has the weight beside each's own fields.
  """
  def weighted(json, read) when is_function(read) do
    list = weighted(json, [{"data", :required, read}])

    if Enum.all?(json, &(&1["weight"] == 0)),
      do: refuse("Weighted list must contain at least one entry with non-zero weight"),
      else: list
  end

  def weighted(json, kinds) do
    list = list(json, &object(&1, [{"weight", :required, fn n -> natural(n) end} | kinds]))
    # Vanilla does not start for such weights either.
    if json |> Enum.map(& &1["weight"]) |> Enum.sum() > @most,
      do: refuse("Sum of weights must be <= #{@most}"),
      else: list
  end

  @doc "One alone or a list (`ExtraCodecs.compactListCodec`)."
  def compact([one], read), do: read.(one)
  def compact(json, read) when is_list(json), do: list(json, read)
  def compact(json, read), do: read.(json)

  @doc "A map whose keys and values are read each."
  def map(json, key, read) when is_map(json) do
    {:compound,
     Map.new(json, fn {name, value} ->
       {:string, name} = key.(name)
       {name, read.(value)}
     end)}
  end

  def map(json, _key, _read), do: refuse("Not a JSON object: #{shown(json)}")

  # ## Values

  def string(text) when is_binary(text), do: {:string, text}
  def string(json), do: refuse("Not a string: #{shown(json)}")

  def flag(true), do: {:byte, 1}
  def flag(false), do: {:byte, 0}
  def flag(json), do: refuse("Not a boolean: #{shown(json)}")

  def one_of(json, names) do
    {:string, name} = tag = string(json)
    if name in names, do: tag, else: refuse("Unknown element name: #{name}")
  end

  def int(json, range \\ nil)

  def int(json, range) when is_number(json) do
    # Its whole part's lowest bits (`LazilyParsedNumber.intValue`).
    <<value::signed-32>> = <<trunc(json)::32>>

    cond do
      range == nil or value in range ->
        {:int, value}

      range == 0..@most ->
        refuse("Value must be non-negative: #{value}")

      range == 1..@most ->
        refuse("Value must be positive: #{value}")

      true ->
        refuse("Value must be within range [#{range.first};#{range.last}]: #{value}")
    end
  end

  def int(json, _range), do: refuse("Not a number: #{shown(json)}")

  def natural(json), do: int(json, 0..@most)
  def positive(json), do: int(json, 1..@most)

  def double(json) when is_number(json), do: NBT.double(json * 1.0)
  def double(json), do: refuse("Not a number: #{shown(json)}")

  def long(json) when is_number(json) do
    <<value::signed-64>> = <<trunc(json)::64>>
    {:long, value}
  end

  def long(json), do: refuse("Not a number: #{shown(json)}")

  @doc "`Vec3`"
  def vector(json), do: json |> fixed(3, &double/1) |> NBT.list()

  # A number too large for a float is infinite for Java; no element has use for one.
  def float(json) when is_number(json) and abs(json) <= @largest,
    do: json |> Kernel.*(1.0) |> Float32.round() |> NBT.float()

  def float(json) when is_number(json), do: refuse("Not a finite number: #{json}")
  def float(json), do: refuse("Not a number: #{shown(json)}")

  def natural_float(json),
    do: float(json, &(&1 >= 0), "Value must be non-negative: ")

  def positive_float(json), do: float(json, &(&1 > 0), "Value must be positive: ")

  defp float(json, fits, reason) do
    tag = float(json)
    if fits.(number(tag)), do: tag, else: refuse("#{reason}#{number(tag)}")
  end

  def float_in(json, low, high), do: within(float(json), Float32.round(low), Float32.round(high))
  def double_in(json, low, high), do: within(double(json), low, high)

  defp within(tag, low, high) do
    if number(tag) < low or number(tag) > high,
      do: refuse("Value must be within range [#{low};#{high}]: #{number(tag)}"),
      else: tag
  end

  def number(tag), do: NBT.to_double(tag)

  def text(json) do
    flags(json)

    case Codec.canonical(Text.from_json(json)) do
      {:ok, text} -> text
      {:error, reason} -> refuse(reason)
    end
  end

  def style(json) do
    flags(json)

    case Codec.canonical_style(Text.from_json(json)) do
      {:ok, style} -> {:compound, style}
      {:error, reason} -> refuse(reason)
    end
  end

  @flags ~w(bold italic underlined strikethrough obfuscated interpret plain hat)

  @doc "Refuses a number for true or false in a text: a tag has numbers for them, JSON does not."
  def flags(json)

  def flags(%{} = json) do
    for {key, value} <- json do
      if key in @flags and not (is_boolean(value) or value == nil), do: flag(value)
      flags(value)
    end
  end

  def flags(list) when is_list(list), do: Enum.each(list, &flags/1)
  def flags(_json), do: :ok

  # ## Names

  def id(json) do
    {:string, text} = string(json)

    case Identifier.parse(text) do
      {:ok, id} -> {:string, id}
      _ -> refuse("Not a valid resource location: #{text}")
    end
  end

  @doc "The name of an element of `registry` there is (`Holder` of it)."
  def held(json, registry) do
    {:string, id} = tag = id(json)

    if known?(registry, id),
      do: tag,
      else: refuse("Failed to get element ResourceKey[#{registry} / #{id}]")
  end

  @doc "An element's name, or one written here."
  def holder(json, registry, _read) when is_binary(json), do: held(json, registry)
  def holder(json, _registry, read), do: read.(json)

  @doc "A tag of `registry`, one of its elements or a list of them (`HolderSetCodec`)."
  def holders(json, registry, read \\ nil)

  def holders("#" <> name, registry, _read) do
    {:string, id} = id(name)

    if is_map_key(Map.get(Tags.current(), registry, %{}), id),
      do: {:string, "#" <> id},
      else: refuse("Missing tag: '#{id}' in '#{registry}'")
  end

  def holders(json, registry, nil), do: compact(json, &held(&1, registry))
  def holders(json, registry, read), do: compact(json, &holder(&1, registry, read))

  @doc "A sound, by its name or as one of a pack's own (`SoundEvent.CODEC`)."
  def sound(json) do
    holder(
      json,
      "minecraft:sound_event",
      &object(&1, [
        {"sound_id", :required, fn id -> id(id) end},
        {"range", :optional, fn n -> lenient(n) end}
      ])
    )
  end

  # `lenientOptionalFieldOf`: what is no number is as if it were not there.
  defp lenient(json) when is_number(json), do: float(json)
  defp lenient(_json), do: nil

  defp known?("minecraft:item", id), do: ItemTypes.known?(id)

  defp known?(registry, id) do
    if BuiltinRegistries.registry?(registry),
      do: BuiltinRegistries.id(registry, id) != nil,
      else: Registries.entry?(registry, id)
  end

  # ## Numbers drawn at random

  @doc "`FloatProviders.codec`, of at least `least` and at most `most`."
  def float_provider(json, least \\ nil, most \\ nil) do
    provider = provided(json)
    {low, high} = bounds(provider)

    cond do
      least && low < Float32.round(least) ->
        refuse("Value provider too low: #{least} [#{low}-#{high}]")

      most && high > Float32.round(most) ->
        refuse("Value provider too high: #{most} [#{low}-#{high}]")

      true ->
        provider
    end
  end

  defp provided(json) when is_number(json), do: float(json)

  defp provided(json) do
    fields = &take(json, for(key <- &1, do: {key, :required, fn n -> float(n) end}))

    case type(json) do
      "constant" ->
        fields.(["value"])["value"]

      "uniform" ->
        range = fields.(~w(min_inclusive max_exclusive))
        ordered(range["min_inclusive"], range["max_exclusive"], &</2)
        typed("uniform", range)

      "clamped_normal" ->
        normal = fields.(~w(mean deviation min max))
        ordered(normal["min"], normal["max"], &<=/2)
        typed("clamped_normal", normal)

      "trapezoid" ->
        shape = fields.(~w(min max plateau))
        trapezoid(shape)
        typed("trapezoid", shape)

      other ->
        refuse("Unknown registry key in minecraft:float_provider_type: minecraft:#{other}")
    end
  end

  defp trapezoid(shape) do
    ordered(shape["min"], shape["max"], &<=/2)
    [low, high, plateau] = Enum.map(~w(min max plateau), &number(shape[&1]))

    if plateau > high - low,
      do: refuse("Plateau can at most be the full span: [#{low}, #{high}]")
  end

  defp ordered(low, high, fits?) do
    {low, high} = {number(low), number(high)}
    if not fits?.(low, high), do: refuse("Max must be larger than min: [#{low}, #{high}]")
  end

  defp bounds({:float, _} = one), do: {number(one), number(one)}

  defp bounds({:compound, fields}) do
    pick = fn keys -> keys |> Enum.find_value(&fields[&1]) |> number() end
    {pick.(~w(min_inclusive min)), pick.(~w(max_exclusive max))}
  end

  @doc "`IntProviders.codec`, of at least `least` and at most `most`."
  def int_provider(json, least, most) do
    provider = int_provider(json)
    {low, high} = reach(provider)

    cond do
      low < least -> refuse("Value provider too low: #{least} [#{low}-#{high}]")
      high > most -> refuse("Value provider too high: #{most} [#{low}-#{high}]")
      true -> provider
    end
  end

  # The least and the most an integer provider gives.
  defp reach({:int, one}), do: {one, one}

  defp reach({:compound, %{"distribution" => entries}}) do
    ends = for {:compound, %{"data" => data}} <- compounds(entries), do: reach(data)
    {ends |> Enum.map(&elem(&1, 0)) |> Enum.min(), ends |> Enum.map(&elem(&1, 1)) |> Enum.max()}
  end

  defp reach({:compound, %{"source" => source} = fields}) do
    {low, high} = reach(source)
    {{:int, least}, {:int, most}} = {fields["min_inclusive"], fields["max_inclusive"]}
    {max(least, low), min(most, high)}
  end

  defp reach({:compound, fields}) do
    pick = fn keys -> keys |> Enum.find_value(&fields[&1]) |> elem(1) end
    {pick.(~w(min_inclusive min)), pick.(~w(max_inclusive max))}
  end

  defp compounds(list),
    do: for(entry <- NBT.items(list), do: with(%{} = one <- entry, do: {:compound, one}))

  @doc "`IntProviders.CODEC`"
  def int_provider(json) when is_number(json), do: int(json)

  def int_provider(json) do
    kind = type(json)
    fields = &take(json, for({key, read} <- &1, do: {key, :required, read}))
    inclusive = [{"min_inclusive", &int/1}, {"max_inclusive", &int/1}]

    case kind do
      "constant" ->
        fields.([{"value", &int/1}])["value"]

      kind when kind in ~w(uniform biased_to_bottom very_biased_to_bottom) ->
        range = fields.(inclusive)
        ordered(range["min_inclusive"], range["max_inclusive"], &<=/2)
        typed(kind, range)

      "clamped" ->
        range = fields.([{"source", &int_provider/1} | inclusive])
        ordered(range["min_inclusive"], range["max_inclusive"], &<=/2)
        typed(kind, range)

      "weighted_list" ->
        typed(kind, fields.([{"distribution", &weighted(&1, fn n -> int_provider(n) end)}]))

      "clamped_normal" ->
        normal = fields.([{"mean", &float/1}, {"deviation", &float/1} | inclusive])
        ordered(normal["min_inclusive"], normal["max_inclusive"], &<=/2)
        typed(kind, normal)

      "trapezoid" ->
        shape = fields.(for key <- ~w(min max plateau), do: {key, &int/1})
        trapezoid(shape)
        typed(kind, shape)

      other ->
        refuse("Unknown registry key in minecraft:int_provider_type: minecraft:#{other}")
    end
  end

  @doc "`MinMaxBounds.Doubles`: a number or its least and most."
  def range(json) when is_number(json), do: double(json)

  def range(json) do
    case take(json, [
           {"min", :optional, fn n -> double(n) end},
           {"max", :optional, fn n -> double(n) end}
         ]) do
      %{"min" => one, "max" => one} ->
        one

      %{"min" => low, "max" => high} = range ->
        if number(low) > number(high),
          do: refuse("Swapped bounds in range: #{number(low)} is higher than #{number(high)}"),
          else: {:compound, range}

      range ->
        {:compound, range}
    end
  end

  defp shown(json) do
    text = JSON.encode!(json)
    if String.length(text) > 200, do: String.slice(text, 0, 200) <> "...", else: text
  end

  @doc """
  A tag that `RegistryFormats` gave as plain terms, for facts made of it: a byte is a
  flag there.
  """
  def plain({:compound, fields}), do: Map.new(fields, fn {key, tag} -> {key, plain(tag)} end)
  def plain({:list, _} = list), do: list |> NBT.items() |> Enum.map(&plain/1)
  def plain({:string, text}), do: text
  def plain({:byte, flag}), do: flag == 1
  def plain({:int_array, numbers}), do: for(<<n::signed-32 <- numbers>>, do: n)
  def plain({type, _} = tag) when type in [:float, :double], do: number(tag)
  def plain({_, number}), do: number
end
