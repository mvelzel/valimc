defmodule Valimc.Commands.Data do
  @moduledoc """
  `/data` (`DataCommands`, VMC-053q1): reads and changes the compound of a
  block entity, an entity or a command storage (`Valimc.Commands.DataAccess`)
  at NBT paths. `modify … compute` needs the number providers of 26.3's data
  packs and is not registered.
  """
  alias Valimc.Commands.{DataAccess, Feedback}
  alias Valimc.Data.NBT
  alias Valimc.Text.{Error, NbtPath, Number, Snbt}

  @doc "The paths of vanilla's tree that do not run."
  def except do
    for target <- ~w(entity block storage),
        operation <- [~w(insert index), ~w(prepend), ~w(append), ~w(set), ~w(merge)],
        {context, position} <- [
          {"default", []},
          {"block", ~w(computePos)},
          {"entity", ~w(computeTarget)}
        ],
        kind <- ~w(float integer),
        do:
          ["data", "modify", target, "target", "targetPath"] ++
            operation ++ ["compute", context] ++ position ++ [kind, "provider"]
  end

  def data(%{literals: ["get", kind]} = arguments, source) do
    access = DataAccess.at(kind, arguments["target"], source)
    tag = DataAccess.read!(access)

    case arguments do
      %{"path" => path, "scale" => scale} ->
        value =
          NBT.to_double(single!(path, tag)) ||
            Error.fail!("commands.data.get.invalid", [path.text])

        result = floor_int(times(value, scale))

        Feedback.success(
          source,
          DataAccess.scaled(access, path, Number.fixed(scale, 2), result),
          false
        )

        result

      %{"path" => path} ->
        tag = single!(path, tag)
        Feedback.success(source, DataAccess.query(access, tag), false)
        size(tag)

      _ ->
        Feedback.success(source, DataAccess.query(access, tag), false)
        1
    end
  end

  def data(%{"nbt" => given, literals: ["merge", kind]} = arguments, source) do
    change!(kind, arguments, source, fn old ->
      merged = if NbtPath.too_deep?(given, 0), do: nil, else: NBT.merge(old, given)

      cond do
        merged == nil -> {:error, Error.new("arguments.nbtpath.too_deep"), old}
        NBT.same?(old, merged) -> {:ok, old, 0}
        true -> {:ok, merged, 1}
      end
    end)
  end

  def data(%{"path" => path, literals: ["remove", kind]} = arguments, source) do
    change!(kind, arguments, source, fn old ->
      {tag, count} = NbtPath.remove(path, old)
      {:ok, tag, count}
    end)
  end

  def data(%{literals: ["modify", kind, operation | from]} = arguments, source) do
    values = values(from, arguments, source)
    path = arguments["targetPath"]

    change!(kind, arguments, source, fn old ->
      case operation do
        "insert" -> NbtPath.insert(path, old, arguments["index"], values)
        "prepend" -> NbtPath.insert(path, old, 0, values)
        "append" -> NbtPath.insert(path, old, -1, values)
        "set" -> NbtPath.set(path, old, List.last(values))
        "merge" -> NbtPath.merge(path, old, values)
      end
    end)
  end

  # `manipulateData`: a change of nothing fails.
  defp change!(kind, arguments, source, fun) do
    access = DataAccess.at(kind, arguments["target"], source)
    count = DataAccess.change!(access, fun)
    if count == 0, do: Error.fail!("commands.data.merge.failed")
    Feedback.success(source, DataAccess.modified(access))
    count
  end

  # ## What `modify` puts in

  defp values(["value"], %{"value" => tag}, _source), do: [tag]

  defp values(["from", kind], arguments, source) do
    tag = DataAccess.read!(DataAccess.at(kind, arguments["source"], source))

    case arguments do
      %{"sourcePath" => path} -> NbtPath.get!(path, tag)
      _ -> [tag]
    end
  end

  defp values(["string", kind], arguments, source) do
    for tag <- values(["from", kind], arguments, source),
        do: {:string, tag |> text!() |> substring(arguments)}
  end

  defp text!({:string, text}), do: text

  defp text!({kind, _} = tag) when kind in [:byte, :short, :int, :long, :float, :double],
    do: Snbt.to_string(tag)

  defp text!(tag), do: Error.fail!("commands.data.modify.expected_value", [Snbt.to_string(tag)])

  # Offsets count UTF-16 units, from the end when they are negative.
  defp substring(text, %{"start" => start} = arguments) do
    units = :unicode.characters_to_binary(text, :utf8, :utf16)
    length = div(byte_size(units), 2)
    offset = fn index -> if index >= 0, do: index, else: length + index end
    {from, to} = {offset.(start), offset.(arguments["end"] || length)}

    if from >= 0 and to <= length and from <= to do
      case units
           |> binary_part(from * 2, (to - from) * 2)
           |> :unicode.characters_to_binary(:utf16) do
        text when is_binary(text) -> text
        # Half of a surrogate pair.
        {_, good, _} -> good <> "�"
      end
    else
      Error.fail!("commands.data.modify.invalid_substring", [from, to])
    end
  end

  defp substring(text, _arguments), do: text

  # ## Results

  @doc "`getSingleTag`: the one tag `path` leads to in `tag`."
  def single!(path, tag) do
    case NbtPath.get!(path, tag) do
      [one] -> one
      _ -> Error.fail!("commands.data.get.multiple")
    end
  end

  @doc "The result of `/data get` on a tag: a number's floor, or how much the tag holds."
  def size({:string, text}),
    do: div(byte_size(:unicode.characters_to_binary(text, :utf8, :utf16)), 2)

  def size({:compound, fields}), do: map_size(fields)
  def size({:list, {_, values}}), do: length(values)
  def size({:byte_array, bytes}), do: byte_size(bytes)
  def size({:int_array, bytes}), do: div(byte_size(bytes), 4)
  def size({:long_array, bytes}), do: div(byte_size(bytes), 8)
  def size(tag), do: tag |> NBT.to_double() |> floor_int()

  defp times(:nan, _scale), do: :nan
  defp times(value, scale) when is_float(value) and is_float(scale), do: product(value, scale)
  defp times(_infinity, scale) when scale == 0.0, do: :nan
  defp times(:infinity, scale), do: if(scale > 0, do: :infinity, else: :neg_infinity)
  defp times(:neg_infinity, scale), do: if(scale > 0, do: :neg_infinity, else: :infinity)

  defp product(value, scale) do
    value * scale
  rescue
    # Too large for a double.
    ArithmeticError -> if value > 0 == scale > 0, do: :infinity, else: :neg_infinity
  end

  # `Mth.floor` to an int.
  defp floor_int(:nan), do: 0
  defp floor_int(:infinity), do: 2_147_483_647
  defp floor_int(:neg_infinity), do: -2_147_483_648
  defp floor_int(value), do: value |> floor() |> max(-2_147_483_648) |> min(2_147_483_647)
end
