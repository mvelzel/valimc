defmodule Valimc.Text.NbtText do
  @moduledoc """
  A tag as vanilla shows it in messages (`NbtUtils.toPrettyComponent`,
  `TextComponentTagVisitor` without indentation, VMC-053q1): names aqua,
  strings green, numbers gold and their suffixes red. Arrays stop at 128
  numbers and nesting at 64 levels, with a gray `<...>`. The entries of a
  compound come in the order of their names, vanilla's in the order of a Java
  hash map.
  """
  alias Valimc.Data.NBT
  alias Valimc.Text
  alias Valimc.Text.Snbt

  @max_length 128
  @max_depth 64

  @doc "`toPrettyComponent`, or with `:plain` the text without colours."
  def component(tag, style \\ :rich) do
    parts = [visit(tag, 0)] |> List.flatten() |> Enum.map(&part(&1, style))

    {:compound, %{"text" => {:string, ""}, "extra" => NBT.list(parts)}}
  end

  defp part({text, color}, :rich), do: Text.literal(text) |> Text.color(color)
  defp part({text, _color}, :plain), do: Text.literal(text)
  defp part(text, _style), do: Text.literal(text)

  defp visit({:string, text}, _depth), do: quoted(text, "green")

  defp visit({type, _} = tag, _depth) when type in [:byte, :short, :long, :float, :double] do
    text = Snbt.to_string(tag)
    {number, suffix} = String.split_at(text, -1)
    [{number, "gold"}, {suffix, "red"}]
  end

  defp visit({:int, value}, _depth), do: {Integer.to_string(value), "gold"}

  defp visit({:byte_array, bytes}, _depth),
    do: array("B", for(<<v::signed-8 <- bytes>>, do: v), {"b", "red"})

  defp visit({:int_array, bytes}, _depth),
    do: array("I", for(<<v::signed-32 <- bytes>>, do: v), [])

  defp visit({:long_array, bytes}, _depth),
    do: array("L", for(<<v::signed-64 <- bytes>>, do: v), {"L", "red"})

  defp visit({:list, {_, []}}, _depth), do: ["[", "]"]
  defp visit({:list, _}, depth) when depth >= @max_depth, do: ["[", folded(), "]"]

  defp visit({:list, _} = list, depth),
    do: [
      "[",
      Enum.intersperse(Enum.map(NBT.items(list), &visit(&1, depth + 1)), [",", " "]),
      "]"
    ]

  defp visit({:compound, fields}, _depth) when fields == %{}, do: ["{", "}"]
  defp visit({:compound, _}, depth) when depth >= @max_depth, do: ["{", folded(), "}"]

  defp visit({:compound, fields}, depth) do
    entries =
      for {name, tag} <- Enum.sort(fields), do: [name(name), ":", " ", visit(tag, depth + 1)]

    ["{", Enum.intersperse(entries, [",", " "]), "}"]
  end

  defp array(prefix, values, suffix) do
    shown = Enum.take(values, @max_length)
    more = length(values) > @max_length

    entries =
      Enum.intersperse(Enum.map(shown, &[" ", {Integer.to_string(&1), "gold"}, suffix]), ",")

    ["[", {prefix, "red"}, ";", entries, if(more, do: [",", folded()], else: []), "]"]
  end

  defp folded, do: {"<...>", "gray"}

  defp name(name) do
    if Regex.match?(~r/\A[A-Za-z0-9._+-]+\z/, name),
      do: {name, "aqua"},
      else: quoted(name, "aqua")
  end

  defp quoted(text, color) do
    text = Snbt.quote_string(text)
    quote = binary_part(text, 0, 1)
    [quote, {binary_part(text, 1, byte_size(text) - 2), color}, quote]
  end
end
