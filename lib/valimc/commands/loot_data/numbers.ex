defmodule Valimc.Commands.LootData.Numbers do
  @moduledoc """
  Numbers of loot data (`ContextIntProvider`, `ContextFloatProvider`), what is
  tested with them (`IntRangePredicate`, `FloatRangePredicate`, `IntLimit`) and an
  enchantment's values by its level (`LevelBasedValue`).

  An int past its range, a division by zero and what comes of them stop the whole
  number, which then counts as 0; what was drawn before stays drawn.
  """
  import Bitwise
  import Valimc.Protocol.DataFields
  alias Valimc.Commands.LootData
  alias Valimc.Commands.LootData.{Attributes, Conditions, Context, Draws}
  alias Valimc.Text.JavaFloat, as: Floats
  alias Valimc.Data.{Mth, NBT}
  alias Valimc.Text.NbtPath
  alias Valimc.World.{CommandStorage, Scoreboard}

  @aggregates ~w(add avg length max min mul)
  @pairs ~w(div floor_div floor_mod mod sub)
  @singles ~w(abs ceil cos floor negate round sin sqrt truncate)

  # ## Reading

  @doc "An int provider's description, or the name of one."
  def read_int(tag), do: holder!(tag, :int, &direct_int/1)

  @doc "An int provider written out."
  def direct_int({type, _} = tag) when type not in [:compound, :list, :string], do: int!(tag)

  def direct_int(tag) do
    case typed!(tag) do
      {"constant", fields} ->
        required!(fields, "value", &int!/1)

      {"binomial", fields} ->
        {:binomial, required!(fields, "n", &read_int/1), required!(fields, "p", &read_float/1)}

      {"from_float", fields} ->
        {:from_float, required!(fields, "input", &read_float/1)}

      {"score", fields} ->
        {:score, required!(fields, "target", &score_holder!/1),
         required!(fields, "score", &string!/1), optional!(fields, "fallback", 0, &read_int/1)}

      {kind, fields} when kind in ~w(floor_div floor_mod) ->
        pair(kind, fields, &read_int/1)

      {kind, fields} when kind in @aggregates and kind != "length" ->
        {kind, required!(fields, "inputs", &holders!(&1, :int, fn tag -> direct_int(tag) end))}

      {kind, fields} when kind in ~w(abs negate) ->
        {kind, required!(fields, "input", &read_int/1)}

      {kind, fields} ->
        shared(kind, fields, &read_int/1, 0)
    end
  end

  @doc "A float provider's description, or the name of one."
  def read_float(tag), do: holder!(tag, :float, &direct_float/1)

  @doc "A float provider written out."
  def direct_float({type, _} = tag) when type not in [:compound, :list, :string], do: float!(tag)

  def direct_float(tag) do
    case typed!(tag) do
      {"constant", fields} ->
        required!(fields, "value", &float!/1)

      {"from_int", fields} ->
        {:from_int, required!(fields, "input", &read_int/1)}

      {"enchantment_level", fields} ->
        {:enchantment_level, required!(fields, "amount", &read_level/1)}

      {kind, fields} when kind in @aggregates ->
        {kind,
         required!(fields, "inputs", &holders!(&1, :float, fn tag -> direct_float(tag) end))}

      {kind, fields} when kind in @singles ->
        {kind, required!(fields, "input", &read_float/1)}

      {kind, fields} ->
        shared(kind, fields, &read_float/1, 0.0)
    end
  end

  # What both kinds of numbers have.
  defp shared("uniform", fields, read, _zero),
    do: {:uniform, required!(fields, "min", read), required!(fields, "max", read)}

  defp shared("pow", fields, read, _zero),
    do: {:pow, required!(fields, "base", read), required!(fields, "exponent", read)}

  defp shared("conditional", fields, read, zero) do
    {:cases,
     [{required!(fields, "condition", &Conditions.read/1), required!(fields, "on_true", read)}],
     optional!(fields, "on_false", zero, read)}
  end

  defp shared("number_dispatcher", fields, read, zero) do
    one = fn tag ->
      fields = fields!(tag)

      {required!(fields, "condition", &Conditions.read/1), required!(fields, "value", read)}
    end

    {:cases, required!(fields, "cases", &list!(&1, one)),
     optional!(fields, "default", zero, read)}
  end

  defp shared("weighted_list", fields, read, _zero) do
    one = fn tag ->
      fields = fields!(tag)
      {required!(fields, "data", read), required!(fields, "weight", &int!(&1, 0..2_147_483_647))}
    end

    choices = required!(fields, "distribution", &list!(&1, one))
    total = choices |> Enum.map(&elem(&1, 1)) |> Enum.sum()
    if total not in 1..2_147_483_647, do: refuse!("Weighted list has no elements")
    {:weighted, choices, total}
  end

  defp shared("storage", fields, read, zero) do
    path =
      required!(fields, "path", fn tag ->
        case tag |> string!() |> NbtPath.of() do
          {:ok, path} -> path
          {:error, _} -> refuse!("it is no path")
        end
      end)

    {:storage, required!(fields, "storage", &id!/1), path,
     optional!(fields, "fallback", zero, read)}
  end

  defp shared("environment_attribute", fields, _read, zero) do
    {types, kind} =
      if is_float(zero),
        do: {~w(float angle_degrees integer), "a float"},
        else: {~w(integer), "an integer"}

    {:attribute, required!(fields, "attribute", &Attributes.number!(&1, types, kind))}
  end

  defp shared(kind, fields, read, _zero) when kind in @pairs, do: pair(kind, fields, read)
  defp shared(kind, _fields, _read, _zero), do: refuse!("there is no number #{kind}")

  defp pair(kind, fields, read),
    do: {kind, required!(fields, "left", read), required!(fields, "right", read)}

  # `ScoreboardNameProviders.CODEC`
  defp score_holder!({:string, _} = tag), do: {:context, Context.entity!(tag)}

  defp score_holder!(tag) do
    case typed!(tag) do
      {"fixed", fields} -> {:fixed, required!(fields, "name", &string!/1)}
      {"context", fields} -> {:context, required!(fields, "target", &Context.entity!/1)}
      {kind, _} -> refuse!("there is no score holder #{kind}")
    end
  end

  @doc "A test of an int or a float: a number, or its least and most."
  def read_range(tag, read)

  def read_range({:compound, fields}, read) when not is_map_key(fields, "type"),
    do: {:between, optional!(fields, "min", nil, read), optional!(fields, "max", nil, read)}

  def read_range(tag, read), do: {:exactly, read.(tag)}

  @doc "`IntLimit`: its least and most."
  def read_limit(tag) do
    fields = fields!(tag)
    {optional!(fields, "min", nil, &read_int/1), optional!(fields, "max", nil, &read_int/1)}
  end

  @doc "`LevelBasedValue`"
  def read_level({type, _} = tag) when type != :compound, do: float!(tag)

  def read_level(tag) do
    case typed!(tag) do
      {"clamped", fields} ->
        {least, most} = {required!(fields, "min", &float!/1), required!(fields, "max", &float!/1)}
        if not Floats.less?(least, most), do: refuse!("Max must be larger than min")
        {:clamped, required!(fields, "value", &read_level/1), least, most}

      {"fraction", fields} ->
        {:fraction, required!(fields, "numerator", &read_level/1),
         required!(fields, "denominator", &read_level/1)}

      {"levels_squared", fields} ->
        {:levels_squared, required!(fields, "added", &float!/1)}

      {"linear", fields} ->
        {:linear, required!(fields, "base", &float!/1),
         required!(fields, "per_level_above_first", &float!/1)}

      {"exponent", fields} ->
        {:exponent, required!(fields, "base", &read_level/1),
         required!(fields, "power", &read_level/1)}

      {"lookup", fields} ->
        {:lookup, required!(fields, "values", &list!(&1, fn tag -> float!(tag) end)),
         required!(fields, "fallback", &read_level/1)}

      {kind, _} ->
        refuse!("there is no level value #{kind}")
    end
  end

  # ## Asking

  @doc "`getInt`"
  def int(number, context) do
    ask_int!(number, context)
  catch
    {:arithmetic, _} -> 0
  end

  @doc "`getFloat`"
  def float(number, context) do
    value = ask_float!(number, context)
    if Floats.finite?(value), do: value, else: 0.0
  catch
    {:arithmetic, _} -> 0.0
  end

  @doc "`getIntUnsafe`: `{:ok, value}`, or `{:error, text}` with what Java's exception says."
  def exact_int(number, context) do
    {:ok, ask_int!(number, context)}
  catch
    {:arithmetic, text} -> {:error, text}
  end

  @doc "`getFloatUnsafe` of a value that has to be finite, as `exact_int/2`."
  def exact_float(number, context) do
    value = ask_float!(number, context)
    if Floats.finite?(value), do: {:ok, value}, else: {:error, Floats.to_string(value)}
  catch
    {:arithmetic, text} -> {:error, text}
  end

  @doc "`IntRangePredicate.test` of the value `ask` gives, which no bounds do not ask for."
  def within_int?(range, context, ask), do: within?(range, context, ask, &int/2)

  @doc "`FloatRangePredicate.test`"
  def within_float?(range, context, ask), do: within?(range, context, ask, &float/2)

  defp within?({:exactly, number}, context, ask, get) do
    value = ask.()
    get.(number, context) == value
  end

  defp within?({:between, nil, nil}, _context, _ask, _get), do: true

  defp within?({:between, min, max}, context, ask, get) do
    value = ask.()
    (min == nil or value >= get.(min, context)) and (max == nil or value <= get.(max, context))
  end

  @doc "`IntLimit.clamp`: the most is at least the least."
  def clamp({min, max}, context, value) do
    min = min && int(min, context)
    max = max && int(max, context)

    cond do
      min != nil and value < min -> min
      max != nil and value > max -> if(min != nil and min > max, do: min, else: max)
      true -> value
    end
  end

  # `getIntUnsafe`
  defp ask_int!(number, _context) when is_integer(number), do: number
  defp ask_int!({:ref, _, id}, context), do: LootData.fetch!(:int, id) |> ask_int!(context)
  defp ask_int!({:from_float, input}, context), do: input |> ask_float!(context) |> whole!()

  defp ask_int!({:attribute, name}, context), do: Attributes.ask(name, context)

  defp ask_int!({:binomial, n, p}, context) do
    n = ask_int!(n, context)
    p = ask_float!(p, context)
    if not Floats.finite?(p), do: throw({:arithmetic, "Invalid value: " <> Floats.to_string(p)})
    Enum.reduce(1..n//1, 0, fn _, count -> if(Draws.float() < p, do: count + 1, else: count) end)
  end

  defp ask_int!({:score, holder, objective, fallback}, context) do
    name =
      case holder do
        {:fixed, name} -> name
        {:context, target} -> Context.score_name(context, target)
      end

    case name && Scoreboard.score(name, objective) do
      %{value: value} -> value
      _ -> ask_int!(fallback, context)
    end
  end

  defp ask_int!({:uniform, min, max}, context) do
    min = ask_int!(min, context)
    Draws.between(min, ask_int!(max, context))
  end

  defp ask_int!({:pow, base, exponent}, context) do
    base = ask_int!(base, context)

    case ask_int!(exponent, context) do
      0 when base == 0 -> throw({:arithmetic, "Result of 0 to the power of 0 is undefined"})
      exponent when exponent < 0 -> throw({:arithmetic, "negative exponent"})
      _ when base in [0, 1] -> base
      exponent when base == -1 -> if rem(exponent, 2) == 0, do: 1, else: -1
      exponent when exponent > 31 -> throw({:arithmetic, "integer overflow"})
      exponent -> base |> Integer.pow(exponent) |> exact!()
    end
  end

  defp ask_int!({:storage, id, path, fallback}, context) do
    case stored(id, path) do
      nil -> ask_int!(fallback, context)
      tag -> NBT.to_integer(cut(tag), 32)
    end
  end

  defp ask_int!({kind, _, _} = number, context) when kind in [:cases, :weighted],
    do: number |> chosen(context) |> ask_int!(context)

  defp ask_int!({kind, inputs}, context) when kind in @aggregates do
    values = for input <- LootData.elements(inputs), do: ask_int!(input, context)

    case kind do
      "add" ->
        values |> Enum.sum() |> long() |> narrow!()

      "mul" ->
        values |> Enum.reduce(1, &long(&1 * &2)) |> narrow!()

      "max" ->
        Enum.max([-2_147_483_648 | values])

      "min" ->
        Enum.min([2_147_483_647 | values])

      "avg" ->
        if values == [],
          do: throw({:arithmetic, "/ by zero"}),
          else: div(Enum.sum(values), length(values))
    end
  end

  defp ask_int!({"abs", input}, context) do
    case ask_int!(input, context) do
      -2_147_483_648 ->
        throw({:arithmetic, "Overflow to represent absolute value of Integer.MIN_VALUE"})

      value ->
        abs(value)
    end
  end

  defp ask_int!({"negate", input}, context), do: exact!(-ask_int!(input, context))

  defp ask_int!({kind, left, right}, context) do
    left = ask_int!(left, context)
    right = ask_int!(right, context)
    if right == 0 and kind != "sub", do: throw({:arithmetic, "/ by zero"})

    case kind do
      "sub" -> exact!(left - right)
      # `Integer.MIN_VALUE / -1` stays what it is.
      "div" -> left |> div(right) |> exact!()
      "mod" -> rem(left, right)
      "floor_div" -> left |> Integer.floor_div(right) |> exact!()
      "floor_mod" -> Integer.mod(left, right)
    end
  end

  # `getFloatUnsafe`
  defp ask_float!(number, _context) when is_float(number) or is_atom(number), do: number
  defp ask_float!({:ref, _, id}, context), do: LootData.fetch!(:float, id) |> ask_float!(context)
  defp ask_float!({:from_int, input}, context), do: Floats.round(ask_int!(input, context) * 1.0)

  defp ask_float!({:attribute, name}, context),
    do: Floats.round(Attributes.ask(name, context) * 1.0)

  defp ask_float!({:enchantment_level, value}, context),
    do: level(value, context[:enchantment_level] || 0)

  defp ask_float!({:uniform, min, max}, context) do
    min = ask_float!(min, context)
    max = ask_float!(max, context)

    if Floats.less?(min, max) or :nan in [min, max],
      do: Draws.float() |> Floats.mul(Floats.sub(max, min)) |> Floats.add(min),
      else: min
  end

  defp ask_float!({:pow, base, exponent}, context) do
    base = ask_float!(base, context)
    exponent = ask_float!(exponent, context)
    if base == 0 and exponent == 0, do: :nan, else: Floats.pow(base, exponent)
  end

  defp ask_float!({:storage, id, path, fallback}, context) do
    case stored(id, path) do
      nil -> ask_float!(fallback, context)
      tag -> tag |> NBT.to_double() |> Floats.round()
    end
  end

  defp ask_float!({kind, _, _} = number, context) when kind in [:cases, :weighted],
    do: number |> chosen(context) |> ask_float!(context)

  defp ask_float!({kind, inputs}, context) when kind in @aggregates do
    values = for input <- LootData.elements(inputs), do: ask_float!(input, context)

    case kind do
      "add" ->
        Enum.reduce(values, 0.0, &Floats.add(&2, &1))

      "mul" ->
        Enum.reduce(values, 1.0, &Floats.mul(&2, &1))

      "max" ->
        Enum.reduce(values, -largest(), &Floats.max(&2, &1))

      "min" ->
        Enum.reduce(values, largest(), &Floats.min(&2, &1))

      "avg" ->
        values |> Enum.reduce(0.0, &Floats.add(&2, &1)) |> Floats.divide(length(values) * 1.0)

      "length" ->
        values |> Enum.reduce(0.0, &Floats.add(&2, Floats.mul(&1, &1))) |> Floats.sqrt()
    end
  end

  defp ask_float!({kind, input}, context) do
    value = ask_float!(input, context)

    case kind do
      "abs" -> Floats.abs(value)
      "negate" -> Floats.negate(value)
      "sqrt" -> Floats.sqrt(value)
      "ceil" -> value |> Floats.int(&ceil/1) |> Kernel.*(1.0) |> Floats.round()
      "round" -> value |> Floats.int(&floor(&1 + 0.5)) |> Kernel.*(1.0) |> Floats.round()
      _ when is_atom(value) -> if kind in ~w(sin cos), do: turn(kind, value), else: value
      "floor" -> :math.floor(value)
      "truncate" -> if value > 0, do: :math.floor(value), else: :math.ceil(value)
      _ -> turn(kind, value)
    end
  end

  # The divisor first, and nothing else for a zero.
  defp ask_float!({"mod", left, right}, context) do
    case ask_float!(right, context) do
      zero when zero == 0 -> :nan
      right -> left |> ask_float!(context) |> Floats.mod(right)
    end
  end

  defp ask_float!({kind, left, right}, context) do
    left = ask_float!(left, context)
    right = ask_float!(right, context)
    if kind == "sub", do: Floats.sub(left, right), else: Floats.divide(left, right)
  end

  # What is no number looks the table's first entry up, one no long holds its last.
  defp turn(_kind, :nan), do: 0.0
  defp turn("sin", :infinity), do: Mth.sin(65_535 / 10_430.378350470453)
  defp turn("cos", value) when is_atom(value), do: turn("sin", :infinity)
  defp turn("sin", value) when is_atom(value), do: -turn("sin", :infinity)
  defp turn("sin", value), do: Mth.sin(value)
  defp turn("cos", value), do: Mth.cos(value)

  defp largest, do: 3.4028234663852886e38

  defp chosen({:cases, cases, default}, context) do
    Enum.find_value(cases, default, fn {condition, number} ->
      if Conditions.test?(condition, context), do: number
    end)
  end

  defp chosen({:weighted, choices, total}, _context) do
    Enum.reduce_while(choices, Draws.int(total), fn {number, weight}, left ->
      if left < weight, do: {:halt, number}, else: {:cont, left - weight}
    end)
  end

  @doc "`LevelBasedValue.calculate`"
  def level(value, _level) when is_float(value) or is_atom(value), do: value

  def level({:clamped, value, least, most}, level) do
    value = level(value, level)

    cond do
      Floats.less?(value, least) -> least
      true -> Floats.min(value, most)
    end
  end

  def level({:fraction, numerator, denominator}, level) do
    case level(denominator, level) do
      zero when zero == 0 -> 0.0
      denominator -> numerator |> level(level) |> Floats.divide(denominator)
    end
  end

  def level({:levels_squared, added}, level), do: Floats.add(level * level * 1.0, added)

  def level({:linear, base, each}, level),
    do: each |> Floats.mul((level - 1) * 1.0) |> Floats.add(base)

  def level({:exponent, base, power}, level),
    do: base |> level(level) |> Floats.pow(level(power, level))

  # Vanilla fails at level 0, which no enchantment has.
  def level({:lookup, values, fallback}, level) do
    if level <= length(values),
      do: Enum.at(values, max(level - 1, 0)),
      else: level(fallback, level)
  end

  # The only tag at the end of the path, if it is a number.
  defp stored(id, path) do
    case NbtPath.get(path, CommandStorage.get(id)) do
      {:ok, [{type, _} = tag]} when type in [:byte, :short, :int, :long, :float, :double] -> tag
      _ -> nil
    end
  end

  # `Number.intValue` cuts a fraction off where a tag's own `intValue` floors it.
  defp cut({type, _} = tag) when type in [:float, :double],
    do: {:int, tag |> NBT.to_double() |> Floats.int()}

  defp cut(tag), do: tag

  # `floatToIntSafe`: a float past a long is cut to its end first.
  defp whole!(value) when is_atom(value), do: overflow!(value)

  defp whole!(value),
    do:
      value
      |> trunc()
      |> max(-9_223_372_036_854_775_808)
      |> min(9_223_372_036_854_775_807)
      |> narrow!()

  # `longToIntSafe`
  defp narrow!(value) when value in -2_147_483_648..2_147_483_647, do: value
  defp narrow!(value), do: overflow!(value)

  defp overflow!(value) do
    text = if is_integer(value), do: Integer.to_string(value), else: Floats.to_string(value)
    throw({:arithmetic, "Value #{text} can't be safely converted to int"})
  end

  # `Math.subtractExact` and its like.
  defp exact!(value) when value in -2_147_483_648..2_147_483_647, do: value
  defp exact!(_value), do: throw({:arithmetic, "integer overflow"})

  # A product of ints past a long goes around.
  defp long(value) do
    <<value::signed-64>> = <<value &&& 0xFFFFFFFFFFFFFFFF::64>>
    value
  end
end
