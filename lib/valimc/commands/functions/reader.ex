defmodule Valimc.Commands.Functions.Reader do
  @moduledoc """
  Reads a `.mcfunction` file and fills in macros (`CommandFunction.fromLines`,
  `StringTemplate` and `MacroFunction`, VMC-053r1).

  A function is `%{id, lines, parameters}`: its lines are commands
  (`Valimc.Commands.compile/2`), or `{:macro, template}` for a line that is
  parsed only once its variables are known; `parameters` are the names those
  lines need, nil for a function without macros.
  """
  alias Valimc.Commands.Source
  alias Valimc.Data.NBT
  alias Valimc.Text
  alias Valimc.Text.{Error, Number, Reader, Render, Snbt}

  @max_length 2_000_000

  @doc "The function in a file, or why vanilla refuses the file."
  def read(id, bytes, level) do
    source = Source.parse_only(level)

    lines =
      bytes
      |> String.replace_invalid()
      |> String.split(["\r\n", "\n", "\r"])
      |> Enum.map(&trim/1)
      |> logical(1, [])
      |> Enum.flat_map(fn {line, number} -> line(line, number, source) end)

    names = for {:macro, template} <- lines, {:variable, name} <- template, do: name
    macro? = Enum.any?(lines, &match?({:macro, _}, &1))

    {:ok, %{id: id, lines: lines, parameters: if(macro?, do: Enum.uniq(names))}}
  catch
    {:refused, reason} -> {:error, reason}
  end

  # Java's `trim`: everything up to a space, control characters too.
  defp trim(<<char, rest::binary>>) when char <= 0x20, do: trim(rest)
  defp trim(line), do: trim_end(line, byte_size(line))

  defp trim_end(_line, 0), do: ""

  defp trim_end(line, size) do
    if :binary.at(line, size - 1) <= 0x20,
      do: trim_end(line, size - 1),
      else: binary_part(line, 0, size)
  end

  # Lines with those a `\` ends joined to the next, each with its first number.
  defp logical([], _number, joined), do: Enum.reverse(joined)

  defp logical([line | rest], number, joined) do
    {line, rest, count} = join(line, rest, 1)
    check_length!(line)
    logical(rest, number + count, [{line, number} | joined])
  end

  defp join(line, rest, count) do
    if String.ends_with?(line, "\\") do
      case rest do
        # The end of the file, with or without a line break before it.
        [] ->
          refuse!("Line continuation at end of file")

        [""] ->
          refuse!("Line continuation at end of file")

        [next | rest] ->
          line = binary_part(line, 0, byte_size(line) - 1) <> next
          check_length!(line)
          join(line, rest, count + 1)
      end
    else
      {line, rest, count}
    end
  end

  # In UTF-16 units, which a string has no more of than bytes.
  defp check_length!(line) when byte_size(line) <= @max_length, do: :ok

  defp check_length!(line) do
    size = div(byte_size(:unicode.characters_to_binary(line, :utf8, :utf16)), 2)

    if size > @max_length,
      do:
        refuse!(
          "Command too long: #{size} characters, contents: #{String.slice(line, 0, 512)}..."
        )
  end

  defp line("", _number, _source), do: []
  defp line("#" <> _, _number, _source), do: []

  defp line("//" <> _ = line, number, _source) do
    refuse!(
      "Unknown or invalid command '#{line}' on line #{number} " <>
        "(if you intended to make a comment, use '#' not '//')"
    )
  end

  defp line("/" <> command = line, number, _source) do
    {name, _} = Reader.read_unquoted_string(Reader.new(command))

    refuse!(
      "Unknown or invalid command '#{line}' on line #{number} " <>
        "(did you mean '#{name}'? Do not use a preceding forwards slash.)"
    )
  end

  defp line("$" <> command, number, _source) do
    case template(command) do
      {:ok, template} ->
        [{:macro, template}]

      {:error, reason} ->
        refuse!("Can't parse function line #{number}: '#{command}' (#{reason})")
    end
  end

  # A copy, so that a kept command does not keep its file.
  defp line(line, number, source) do
    case Valimc.Commands.compile(:binary.copy(line), source) do
      {:ok, command} -> [command]
      {:error, error} -> refuse!("Whilst parsing command on line #{number}: #{message(error)}")
    end
  end

  defp refuse!(reason), do: throw({:refused, reason})

  @doc "`CommandSyntaxException.getMessage`: the English message and where it went wrong."
  def message(%Error{input: input, cursor: cursor} = error)
      when input == nil or cursor < 0,
      do: Render.string(error.message)

  def message(%Error{} = error) do
    reader = Reader.new(error.input)
    cursor = min(reader.size, error.cursor)
    dots = if cursor > 10, do: "...", else: ""
    context = Reader.slice(reader, max(0, cursor - 10), cursor)

    "#{Render.string(error.message)} at position #{error.cursor}: #{dots}#{context}<--[HERE]"
  end

  # ## Macros

  @doc "The parts of a macro line: texts, and `{:variable, name}` for each `$(name)`."
  def template(text), do: template(text, [])

  defp template(text, parts) do
    case :binary.split(text, "$(") do
      [_] when parts == [] ->
        {:error, "No variables in macro"}

      [""] ->
        {:ok, Enum.reverse(parts)}

      [rest] ->
        {:ok, Enum.reverse([rest | parts])}

      [before, rest] ->
        case :binary.split(rest, ")") do
          [_] ->
            {:error, "Unterminated macro variable"}

          [name, rest] ->
            if name =~ ~r/\A[\p{L}\p{Nd}_]*\z/u,
              do: template(rest, [{:variable, name}, before | parts]),
              else: {:error, "Invalid macro variable name '#{name}'"}
        end
    end
  end

  @doc """
  The commands of `function` with the compound `arguments` (nil for none) in its
  macros, or the message of a `FunctionInstantiationException`.
  """
  def instantiate(%{parameters: nil} = function, _arguments, _level), do: {:ok, function.lines}

  def instantiate(%{id: id}, nil, _level),
    do: {:error, Text.translatable("commands.function.error.missing_arguments", [id])}

  def instantiate(%{id: id} = function, {:compound, fields}, level) do
    source = Source.parse_only(level)

    case Enum.find(function.parameters, &(not is_map_key(fields, &1))) do
      nil ->
        values = Map.new(function.parameters, &{&1, value(fields[&1])})
        {:ok, Enum.map(function.lines, &filled(&1, values, id, source))}

      missing ->
        {:error, Text.translatable("commands.function.error.missing_argument", [id, missing])}
    end
  catch
    {:refused, reason} when is_binary(reason) -> {:error, Text.literal(reason)}
    {:refused, reason} -> {:error, reason}
  end

  defp filled({:macro, template}, values, id, source) do
    command =
      Enum.map_join(template, fn
        {:variable, name} -> values[name]
        text -> text
      end)

    check_length!(command)

    case Valimc.Commands.compile(command, source) do
      {:ok, command} ->
        command

      {:error, %{message: message} = error} ->
        # What loot data asks for in vain is looked at once every line is read.
        reason =
          if message == Text.translatable("argument.resource.validation_failed"),
            do: {"validation", [id, "Failed to validate function '#{id}': #{command}"]},
            else: {"parse", [id, command, message(error)]}

        {key, arguments} = reason
        throw({:refused, Text.translatable("commands.function.error.#{key}", arguments)})
    end
  end

  defp filled(command, _values, _id, _source), do: command

  # `MacroFunction.stringify`.
  defp value({:string, text}), do: text

  defp value({kind, number}) when kind in [:byte, :short, :int, :long],
    do: Integer.to_string(number)

  defp value({kind, _} = tag) when kind in [:float, :double] do
    case NBT.to_double(tag) do
      number when is_float(number) -> Number.short(number, 15)
      :infinity -> "∞"
      :neg_infinity -> "-∞"
      _ -> "NaN"
    end
  end

  defp value(tag), do: Snbt.to_string(tag)
end
