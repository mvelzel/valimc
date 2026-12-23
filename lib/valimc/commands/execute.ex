defmodule Valimc.Commands.Execute do
  @moduledoc """
  `/execute` (`ExecuteCommand`, VMC-083) with its `in`, `positioned`, `at`,
  `as` and `run` branches, `if|unless score` and `store result|success score`
  (VMC-052b). Each modifier changes the command source: `in` its dimension,
  `positioned` its position (or an entity's), `at` an entity's position,
  rotation and dimension, `as` the player it runs as; a selector forks it
  once per entity, none running nothing, and a condition keeps or drops it.
  `store` writes the command's result or success to scores once it has run.
  `run` runs the rest of the line once per source; a condition can also end
  the command. The other conditions and stores, `summon`, `on` and the other
  modifiers wait, and `as` takes players only.
  """
  alias Valimc.Commands.Parser.Dispatcher.Context
  alias Valimc.Commands.{Feedback, ScoreHolders, Source, Targets}
  alias Valimc.Text
  alias Valimc.Text.{Error, Range}
  alias Valimc.World.{Dimension, Scoreboard}

  @doc "The vanilla paths of `/execute` that run (`Valimc.Commands.Parser.Tree`'s branches)."
  def branches,
    do:
      [
        ~w(execute run),
        ~w(execute in dimension),
        ~w(execute positioned pos),
        ~w(execute positioned as targets),
        ~w(execute at targets),
        ~w(execute as targets),
        ~w(execute store result score targets objective),
        ~w(execute store success score targets objective)
      ] ++
        for(
          condition <- ~w(if unless),
          test <-
            [~w(matches range)] ++ for(c <- ~w(= < <= > >=), do: [c, "source", "sourceObjective"]),
          do: ["execute", condition, "score", "target", "targetObjective" | test]
        )

  @doc """
  Runs the command a parse ends in (`handler` with its `arguments`) once for
  each source the parse's modifiers make from `source`: its result, 0 without
  a source. After a forking modifier it is the number of sources it succeeded
  for, and a source's failure is silent, as vanilla's is. Called with the
  arguments alone, the command is a condition that ends the line.
  """
  def fork({%Context{} = context, handler, arguments}, source) do
    {sources, forked} = sources(context, [source], false)

    results =
      Enum.map(sources, fn source ->
        try do
          run(source, handler, arguments)
        catch
          {:command_syntax, _} when forked -> nil
        end
      end)

    if forked, do: Enum.count(results, & &1), else: List.first(results, 0)
  end

  def fork(%{literals: [condition, "score" | test]} = arguments, source) do
    if score?(test, arguments, source) == (condition == "if") do
      Feedback.success(source, Text.translatable("commands.execute.conditional.pass"), false)
      1
    else
      Error.fail!("commands.execute.conditional.fail")
    end
  end

  @doc """
  Runs a command's handler for one source and calls the source's callbacks
  with its result, or with its failure before throwing it on.
  """
  def run(source, {module, function}, arguments) do
    result = apply(module, function, [arguments, source])
    result = if is_integer(result), do: result, else: 1
    for callback <- source.callbacks, do: callback.(true, result)
    result
  catch
    {:command_syntax, _} = error ->
      for callback <- source.callbacks, do: callback.(false, 0)
      throw(error)
  end

  # Every context but the last is one modifier (or `run`), redirecting on,
  # or an alias (`tp`) redirecting to its command.
  defp sources(%Context{child: nil}, sources, forked), do: {sources, forked}

  defp sources(%Context{nodes: [{%{path: [name | _]}, _} | _], child: child}, sources, forked)
       when name != "execute",
       do: sources(child, sources, forked)

  defp sources(%Context{child: child} = context, sources, forked) do
    names = for {node, _} <- context.nodes, node.name != "execute", do: node.name
    {last, _} = List.last(context.nodes)
    forked = forked or last.fork
    arguments = Map.new(context.arguments, fn {name, {value, _range}} -> {name, value} end)

    sources =
      Enum.flat_map(sources, fn source ->
        try do
          modify(names, arguments, source)
        catch
          {:command_syntax, _} when forked -> []
        end
      end)

    sources(child, sources, forked)
  end

  defp modify(["run"], _arguments, source), do: [source]

  defp modify(["in", "dimension"], %{"dimension" => id}, source) do
    case Dimension.parse(id) do
      {:ok, dimension} -> [%{source | dimension: dimension}]
      :error -> Error.fail!("argument.dimension.invalid", [id])
    end
  end

  defp modify(["positioned", "pos"], %{"pos" => pos}, source),
    do: [%{source | position: Source.position(source, pos)}]

  defp modify(["positioned", "as", "targets"], %{"targets" => selector}, source),
    do: for(e <- Targets.entities(source, selector), do: %{source | position: {e.x, e.y, e.z}})

  defp modify(["at", "targets"], %{"targets" => selector}, source) do
    for e <- Targets.entities(source, selector) do
      %{
        source
        | position: {e.x, e.y, e.z},
          rotation: {e.yaw, e.pitch},
          dimension: Map.get(e, :dimension, :overworld)
      }
    end
  end

  defp modify(["as", "targets"], %{"targets" => selector}, source) do
    for e <- Targets.entities(source, selector) do
      if Map.get(e, :kind) == :body,
        do: Error.refuse!("Running as an entity that is not a player is not supported yet")

      %{source | player: e, name: e.name}
    end
  end

  defp modify(["store", kind, "score", "targets", "objective"], arguments, source) do
    holders = ScoreHolders.all(source, arguments["targets"])
    objective = Valimc.Commands.Scoreboard.objective!(arguments["objective"])

    [
      stored(source, kind, fn value ->
        Scoreboard.run(:set_scores, [holders, objective.name, value])
      end)
    ]
  end

  defp modify([condition, "score", "target", "targetObjective" | test], arguments, source) do
    test = Enum.reject(test, &(&1 in ["range", "source", "sourceObjective"]))
    if score?(test, arguments, source) == (condition == "if"), do: [source], else: []
  end

  # `store result|success`: what `write` is called with once the command has run.
  defp stored(source, kind, write) do
    Source.with_callback(source, fn success, result ->
      write.(if(kind == "result", do: result, else: if(success, do: 1, else: 0)))
    end)
  end

  # `checkScore`: a holder without the score matches nothing.
  defp score?([test], arguments, source) do
    value = value(arguments["target"], arguments["targetObjective"], source)

    case test do
      "matches" ->
        value != nil and Range.matches?(arguments["range"], value)

      _ ->
        other = value(arguments["source"], arguments["sourceObjective"], source)
        value != nil and other != nil and compare(test, value, other)
    end
  end

  defp value(target, objective, source) do
    holder = ScoreHolders.one(source, target)
    objective = Valimc.Commands.Scoreboard.objective!(objective)
    with %{value: value} <- Scoreboard.score(holder.name, objective.name), do: value
  end

  defp compare("=", a, b), do: a == b
  defp compare("<", a, b), do: a < b
  defp compare("<=", a, b), do: a <= b
  defp compare(">", a, b), do: a > b
  defp compare(">=", a, b), do: a >= b
end
