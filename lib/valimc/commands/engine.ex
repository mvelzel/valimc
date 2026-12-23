defmodule Valimc.Commands.Engine do
  @moduledoc """
  Runs commands as vanilla's `ExecutionContext` (VMC-053r1): one queue for a
  command line and all it calls, in the process that runs it.

  A command (`compile/3`) is its steps and what it ends in. A step changes the
  sources (`Valimc.Commands.Execute`), or is one of the two that queue work of
  their own: `return run` and `execute if function`. `/function` and `/return`
  end in the queue too (`queue: true` in `Valimc.Commands.registry/0`): their
  handler gets this struct and the frame, and returns the struct, or `{:error,
  error, engine}` for a failure that keeps what it had queued.

  What runs belongs to a frame, a function call's, `{depth, callbacks,
  discard}`: who hears its return value, and the depth from which on a return
  drops what is queued. A callback is a function of `(success, result)`, or
  `{:held, ref, fun}`, which changes a value this run holds.

  Bounds: `max_command_sequence_length` commands, calls and modifiers for the
  whole run, `max_command_forks` sources for a step
  (`Valimc.Commands.Execute.step/3`), and #{1_000_000} queued entries, where
  vanilla allows ten million.
  """
  require Logger
  alias Valimc.Commands.{Execute, Feedback, Functions, Source}
  alias Valimc.Commands.Parser.Dispatcher.Context
  alias Valimc.World.GameRules

  @max_queue 1_000_000

  defmodule Command do
    @moduledoc "A parsed command: its text, its steps, and the handler it ends in."
    defstruct [:input, :handler, :arguments, steps: [], queue: false]
  end

  defstruct [:limit, :quota, queue: [], new: [], size: 0, held: %{}]

  @top {0, [], 0}

  @doc """
  The command of a finished parse (`Valimc.Commands.parse/2`). Its terms hold
  no nodes of the tree, so a library of them stays small.
  """
  def compile(input, {handler, queue}, arguments, %Context{} = context) do
    %Command{
      input: input,
      handler: handler,
      queue: queue,
      arguments: arguments,
      steps: steps(context)
    }
  end

  # Every context but the last is a modifier, `run`, or an alias (`tp`)
  # leading to its command.
  defp steps(%Context{child: nil}), do: []

  defp steps(%Context{nodes: nodes, child: child} = context) do
    [{%{path: [root | _]}, _} | _] = nodes
    names = for {%{path: [_, _ | _], name: name}, _} <- nodes, do: name
    literals = for {%{type: :literal, path: [_, _ | _], name: n}, _} <- nodes, do: n
    {last, _} = List.last(nodes)
    arguments = Map.new(context.arguments, fn {name, {value, _range}} -> {name, value} end)

    case {root, names} do
      {"execute", ["run"]} -> []
      {"execute", [expected, "function", _]} -> [{:function, expected, arguments["name"]}]
      {"execute", _} -> [{:modify, names, literals, arguments, last.fork}]
      {"return", _} -> [:return]
      _ -> []
    end ++ steps(child)
  end

  @doc "Runs `command` for `source` with all it calls."
  def run(%Command{} = command, %Source{} = source),
    do: start({@top, {:start, command, source}})

  @doc "Runs the lines of a function for `source` with all they call."
  def run_function(lines, %Source{} = source),
    do: start({@top, {:call, lines, source.callbacks, false, %{source | callbacks: []}}})

  defp start(entry) do
    limit = max(1, GameRules.get(:max_command_sequence_length))
    loop(push(%__MODULE__{limit: limit, quota: limit, new: [entry]}))
  end

  # ## The queue

  @doc "Queues `action` in `frame`, behind what this step has queued."
  def queue(%__MODULE__{} = engine, frame, action),
    do: %{engine | new: [{frame, action} | engine.new]}

  @doc "A call of a function's `lines`; `parent` has its return drop the caller's frame too."
  def call(lines, callbacks, parent, source), do: {:call, lines, callbacks, parent, source}

  @doc "Drops what is queued at the frame's depth or above."
  def discard(%__MODULE__{} = engine, {_, _, depth}) do
    {dropped, kept} = Enum.split_while(engine.queue, fn {{at, _, _}, _} -> at >= depth end)
    %{engine | queue: kept, size: engine.size - length(dropped)}
  end

  @doc "Holds `value` for the run's callbacks: `{ref, engine}`."
  def hold(engine, value) do
    ref = make_ref()
    {ref, %{engine | held: Map.put(engine.held, ref, value)}}
  end

  @doc "Tells `callbacks` a result, in order."
  def answer(engine, callbacks, success, result) do
    Enum.reduce(callbacks, engine, fn
      {:held, ref, fun}, engine ->
        %{engine | held: Map.update!(engine.held, ref, &fun.(success, result, &1))}

      fun, engine ->
        fun.(success, result)
        engine
    end)
  end

  defp loop(%{quota: quota} = engine) when quota <= 0,
    do: Logger.info("Command execution stopped due to limit (executed #{engine.limit} commands)")

  defp loop(%{size: size}) when size > @max_queue,
    do:
      Logger.error("Command execution stopped due to command queue overflow (max #{@max_queue})")

  defp loop(%{queue: []}), do: :ok

  defp loop(%{queue: [{frame, action} | queue]} = engine),
    do: %{engine | queue: queue, size: engine.size - 1} |> act(action, frame) |> push() |> loop()

  defp push(%{new: []} = engine), do: engine

  defp push(%{new: new} = engine) do
    {queue, size} =
      Enum.reduce(new, {engine.queue, engine.size}, fn entry, {queue, size} ->
        {[entry | queue], size + 1}
      end)

    %{engine | queue: queue, size: size, new: []}
  end

  defp cost(engine), do: %{engine | quota: engine.quota - 1}

  # ## What is queued

  # A command from its start.
  defp act(engine, {:start, command, source}, frame),
    do: steps(engine, command, source, [source], {false, false}, frame)

  # The rest of a command, after a step that queued something.
  defp act(engine, {:continue, command, original, sources, modifiers}, frame) do
    {sources, engine} =
      case sources do
        {:held, ref} ->
          {held, rest} = Map.pop!(engine.held, ref)
          {Enum.reverse(held), %{engine | held: rest}}

        sources ->
          {sources, engine}
      end

    steps(engine, command, original, sources, modifiers, frame)
  end

  # What a command ends in, for one source.
  defp act(engine, {:execute, command, forked, source}, _frame) do
    %{handler: {module, function}, arguments: arguments} = command
    engine = cost(engine)

    result =
      try do
        {:ok, apply(module, function, [arguments, source])}
      catch
        {:command_syntax, error} -> {:error, error}
      end

    case result do
      {:ok, result} ->
        answer(engine, source.callbacks, true, if(is_integer(result), do: result, else: 1))

      {:error, error} ->
        engine = answer(engine, source.callbacks, false, 0)
        failed(source, error, forked)
        engine
    end
  end

  # `ContinuationTask`: one at a time, so that a long list is not queued whole.
  defp act(engine, {:each, [one | rest], make}, frame) do
    engine = queue(engine, frame, make.(one))
    if rest == [], do: engine, else: queue(engine, frame, {:each, rest, make})
  end

  defp act(engine, {:call, lines, callbacks, parent, source}, {depth, _, discard}) do
    frame = {depth + 1, callbacks, if(parent, do: discard, else: depth + 1)}
    engine |> cost() |> each(frame, lines, &{:start, &1, source})
  end

  # `FallthroughTask`: a return that ran nothing fails.
  defp act(engine, :fallthrough, {_, callbacks, _} = frame),
    do: engine |> answer(callbacks, false, 0) |> discard(frame)

  # `IsolatedCall`: the functions of `if function` for one source.
  defp act(engine, {:isolated, functions, callback, source}, {depth, _, _}) do
    frame = {depth + 1, [callback], depth + 1}

    functions
    |> Enum.reduce(engine, &queue(&2, frame, call(&1, [callback], true, source)))
    |> queue(frame, :fallthrough)
  end

  # What several functions returned, together.
  defp act(engine, {:sum, ref, callbacks}, _frame) do
    case Map.pop!(engine.held, ref) do
      {nil, held} -> %{engine | held: held}
      {sum, held} -> answer(%{engine | held: held}, callbacks, true, sum)
    end
  end

  defp each(engine, _frame, [], _make), do: engine
  defp each(engine, frame, list, make), do: queue(engine, frame, {:each, list, make})

  # ## `BuildContexts`

  defp steps(engine, %{steps: []} = command, _original, sources, modifiers, frame),
    do: finish(engine, command, sources, modifiers, frame)

  defp steps(engine, %{steps: [step | rest]} = command, original, sources, modifiers, frame) do
    command = %{command | steps: rest}
    {forked, returning} = modifiers

    case step do
      :return when sources == [] ->
        if returning, do: queue(engine, frame, :fallthrough), else: engine

      :return ->
        engine
        |> discard(frame)
        |> queue(frame, {:continue, command, original, sources, {forked, true}})

      {:function, expected, name} ->
        conditions(engine, {expected, name}, command, original, sources, {true, returning}, frame)

      {:modify, _, _, _, fork} ->
        modifiers = {forked or fork, returning}

        case Execute.step(step, sources, forked or fork) do
          {:ok, sources} ->
            engine |> cost() |> steps(command, original, sources, modifiers, frame)

          {:error, error} ->
            failed(original, error, forked or fork)
            cost(engine)
        end
    end
  end

  defp finish(engine, _command, [], {_, returning}, frame),
    do: if(returning, do: queue(engine, frame, :fallthrough), else: engine)

  defp finish(engine, %{queue: true} = command, sources, modifiers, frame) do
    %{handler: {module, function}, arguments: arguments} = command

    Enum.reduce(sources, engine, fn source, engine ->
      made =
        try do
          apply(module, function, [arguments, source, modifiers, frame, engine])
        catch
          {:command_syntax, error} -> {:error, error, engine}
        end

      with {:error, error, engine} <- made do
        failed(source, error, elem(modifiers, 0))
        answer(engine, source.callbacks, false, 0)
      end
    end)
  end

  # A return runs its command for one source only, whose result is the frame's.
  defp finish(engine, command, [source | _], {forked, true}, {_, callbacks, _} = frame) do
    source = %{source | callbacks: source.callbacks ++ callbacks}
    queue(engine, frame, {:execute, command, forked, source})
  end

  defp finish(engine, command, sources, {forked, false}, frame),
    do: each(engine, frame, sources, &{:execute, command, forked, &1})

  # `scheduleFunctionConditionsAndTest`: the functions run for each source, and
  # the command goes on with the sources for which one returned as `expected`.
  defp conditions(engine, {expected, name}, command, original, sources, modifiers, frame) do
    case Functions.conditions(name) do
      {:ok, []} ->
        engine

      # Silent, as every failure behind a fork.
      {:error, _} ->
        engine

      {:ok, functions} ->
        {ref, engine} = hold(engine, [])

        sources
        |> Enum.reduce(engine, fn source, engine ->
          passed = fn _success, result, passed ->
            if result != 0 == (expected == "if"), do: [source | passed], else: passed
          end

          inside = Functions.inside(source)
          queue(engine, frame, {:isolated, functions, {:held, ref, passed}, inside})
        end)
        |> queue(frame, {:continue, command, original, {:held, ref}, modifiers})
    end
  end

  # `handleError`: a failure behind a fork is silent.
  defp failed(_source, _error, true), do: :ok
  defp failed(source, error, false), do: Feedback.failure(source, error.message)
end
