defmodule Valimc.Commands.Functions do
  @moduledoc """
  The functions of the world's data packs, and `/function` and `/return`
  (`ServerFunctionManager`, `FunctionCommand`, `ReturnCommand`, VMC-053r1).

  `Valimc.Commands.Datapacks` publishes the library: each function read
  (`Valimc.Commands.Functions.Reader`), and each tag as the functions it holds
  that exist. Commands read it where they run. `Valimc.Commands.Engine` runs
  the lines.
  """
  alias Valimc.Commands.{DataAccess, Engine, Feedback, Source}
  alias Valimc.Commands.Functions.Reader
  alias Valimc.Text
  alias Valimc.Text.Error

  @empty %{functions: %{}, tags: %{}}

  @doc "Publishes the functions, by ID, and the tags, each its functions' IDs in order."
  def publish(functions, tags) do
    library = %{functions: functions, tags: tags}
    # A new term makes every process look for the old one.
    if library != library(), do: :persistent_term.put(__MODULE__, library)
    :ok
  end

  defp library, do: :persistent_term.get(__MODULE__, @empty)

  def get(id), do: library().functions[id]

  @doc "The functions of a tag; one that does not exist has none."
  def tag(id) do
    %{functions: functions, tags: tags} = library()
    for member <- Map.get(tags, id, []), do: functions[member]
  end

  @doc "What an argument of `minecraft:function` names: `{:ok, functions}` or an error."
  def named({:tag, id}) do
    if is_map_key(library().tags, id),
      do: {:ok, tag(id)},
      else: {:error, Error.new("arguments.function.tag.unknown", [id])}
  end

  def named({:function, id}) do
    case get(id) do
      nil -> {:error, Error.new("arguments.function.unknown", [id])}
      function -> {:ok, [function]}
    end
  end

  @doc "The permission level of a function's commands (`function-permission-level`)."
  def level, do: Valimc.config(:function_level)

  @doc """
  The names to complete a function with, with those of tags and functions that
  `/schedule` takes too.
  """
  def names do
    %{functions: functions, tags: tags} = library()
    Enum.map(Map.keys(tags), &("#" <> &1)) ++ Map.keys(functions)
  end

  def suggest(["function", "name"], _arguments, _source), do: {:resources, names()}

  def suggest(_path, _arguments, _source),
    do: {:resources, Valimc.World.CommandStorage.ids()}

  @doc "`source` inside a function: silent, as an operator, its callbacks not heard."
  def inside(source), do: %{source | silent: true, level: max(source.level, 2), callbacks: []}

  @doc "The lines of each function `if function` runs."
  def conditions(name) do
    with {:ok, functions} <- named(name) do
      Enum.reduce_while(functions, {:ok, []}, fn function, {:ok, lines} ->
        case instantiate(function, nil) do
          {:ok, more} -> {:cont, {:ok, lines ++ [more]}}
          {:error, error} -> {:halt, {:error, error}}
        end
      end)
    end
  end

  defp instantiate(function, arguments) do
    case Reader.instantiate(function, arguments, level()) do
      {:ok, lines} ->
        {:ok, lines}

      {:error, reason} ->
        {:error, Error.new("commands.function.instantiationFailure", [function.id, reason])}
    end
  end

  @doc """
  Runs a function without arguments as `source`, with all it calls, in the
  calling process; one with macros does not run (`ServerFunctionManager.execute`).
  """
  def run(function, %Source{} = source) do
    with {:ok, lines} <- Reader.instantiate(function, nil, level()),
         do: Engine.run_function(lines, source)

    :ok
  end

  # ## `/function`

  @doc "Queues the functions named, with the compound given for their macros."
  def function(%{"name" => {_, id} = name} = arguments, source, modifiers, frame, engine) do
    functions =
      case named(name) do
        {:ok, []} -> Error.fail!("commands.function.scheduled.no_functions", [id])
        {:ok, functions} -> functions
        {:error, error} -> Error.throw!(error)
      end

    given = given(arguments, source)
    Feedback.success(source, scheduled(functions))
    call(functions, given, source, modifiers, frame, engine)
  end

  defp given(%{"arguments" => compound}, _source), do: compound

  defp given(%{"source" => named, literals: ["with", kind]} = arguments, source) do
    tag = DataAccess.read!(DataAccess.at(kind, named, source))

    case arguments do
      %{"path" => path} ->
        case Valimc.Commands.Data.single!(path, tag) do
          {:compound, _} = compound ->
            compound

          {type, _} ->
            Error.fail!("commands.function.error.argument_not_compound", [type_name(type)])
        end

      _ ->
        tag
    end
  end

  defp given(_arguments, _source), do: nil

  # `TagType.getName`.
  defp type_name(:byte_array), do: "BYTE[]"
  defp type_name(:int_array), do: "INT[]"
  defp type_name(:long_array), do: "LONG[]"
  defp type_name(type), do: type |> Atom.to_string() |> String.upcase()

  defp scheduled([%{id: id}]), do: Text.translatable("commands.function.scheduled.single", [id])

  defp scheduled(functions) do
    ids = Text.join(Enum.map(functions, &Text.literal(&1.id)))
    Text.translatable("commands.function.scheduled.multiple", [ids])
  end

  # `queueFunctionsAsReturn`: the first that returns answers for the caller too.
  defp call(functions, given, source, {_forked, true}, {_, returned, _} = frame, engine) do
    heard = source.callbacks ++ returned

    with %Engine{} = engine <- each(engine, frame, functions, given, source, heard, true),
         do: Engine.queue(engine, frame, :fallthrough)
  end

  # Several functions give the sum of what they return, once all have run.
  defp call([_, _ | _] = functions, given, %{callbacks: [_ | _]} = source, _, frame, engine) do
    {ref, engine} = Engine.hold(engine, nil)
    add = {:held, ref, fn _success, result, sum -> wrap((sum || 0) + result) end}

    with %Engine{} = engine <- each(engine, frame, functions, given, source, [add], false),
         do: Engine.queue(engine, frame, {:sum, ref, source.callbacks})
  end

  defp call(functions, given, source, _modifiers, frame, engine),
    do: each(engine, frame, functions, given, source, source.callbacks, false)

  # What was queued before a function that cannot run still runs.
  defp each(engine, frame, functions, given, source, callbacks, parent) do
    inside = inside(source)

    Enum.reduce_while(functions, engine, fn %{id: id} = function, engine ->
      case instantiate(function, given) do
        {:ok, lines} ->
          call = Engine.call(lines, told(source, id) ++ callbacks, parent, inside)
          {:cont, Engine.queue(engine, frame, call)}

        {:error, error} ->
          {:halt, {:error, error, engine}}
      end
    end)
  end

  defp told(%{silent: true}, _id), do: []

  defp told(source, id) do
    [
      fn _success, result ->
        Feedback.success(source, Text.translatable("commands.function.result", [id, result]))
      end
    ]
  end

  defp wrap(sum) do
    <<wrapped::signed-32>> = <<sum::32>>
    wrapped
  end

  # ## `/return`

  @doc "Ends the function it is in with a value, or as failed."
  def return(arguments, source, _modifiers, {_, returned, _} = frame, engine) do
    {success, result} =
      case arguments do
        %{"value" => value} -> {true, value}
        %{literals: ["fail"]} -> {false, 0}
      end

    engine
    |> Engine.answer(source.callbacks ++ returned, success, result)
    |> Engine.discard(frame)
  end
end
