defmodule Valimc.Commands.Execute do
  @moduledoc """
  `/execute` (`ExecuteCommand`, VMC-083, VMC-052b, VMC-053q3). Each modifier
  changes the command source: `in` its dimension, `positioned` its position,
  `at` an entity's position, rotation and dimension, `rotated` and `facing`
  its rotation, `align` and `anchored` where it stands, `as`, `on` and
  `summon` the entity it runs as; a selector or relation forks it once per
  entity, none running nothing, and a condition (`Commands.Conditions`) keeps
  or drops it. `store` writes the command's result or success once it has run
  (`Source.with_callback/2`). `run` runs the rest of the line once per source;
  a condition can also end the command.

  A step may make fewer sources than the `max_command_forks` rule; more end the
  command with `command.forkLimit`, as vanilla bounds it.
  """
  alias Valimc.Commands.Parser.{Coordinates, Dispatcher.Context}

  alias Valimc.Commands.{
    BossBars,
    Conditions,
    DataAccess,
    Entities,
    Relations,
    ScoreHolders,
    Source,
    Targets
  }

  alias Valimc.Data.{Float32, NBT}
  alias Valimc.Text.{Error, NbtPath}
  alias Valimc.World
  alias Valimc.World.{GameRules, Scoreboard, View}

  @numbers ~w(int float short long double byte)
  @relations ~w(owner leasher target attacker vehicle controller origin passengers)

  @doc "The vanilla paths of `/execute` that run (`Valimc.Commands.Parser.Tree`'s branches)."
  def branches do
    stores =
      [~w(score targets objective), ~w(bossbar id value), ~w(bossbar id max)] ++
        for(
          kind <- ~w(entity block storage),
          number <- @numbers,
          do: [kind, "target", "path", number, "scale"]
        )

    [
      ~w(execute run),
      ~w(execute in dimension),
      ~w(execute positioned pos),
      ~w(execute positioned as targets),
      ~w(execute positioned over heightmap),
      ~w(execute rotated rot),
      ~w(execute rotated as targets),
      ~w(execute facing pos),
      ~w(execute facing entity targets anchor),
      ~w(execute align axes),
      ~w(execute anchored anchor),
      ~w(execute at targets),
      ~w(execute as targets),
      ~w(execute summon entity)
    ] ++
      for(relation <- @relations, do: ["execute", "on", relation]) ++
      for(kind <- ~w(result success), store <- stores, do: ["execute", "store", kind | store]) ++
      for(expected <- ~w(if unless), path <- Conditions.paths(), do: ["execute", expected | path])
  end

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

  def fork(%{literals: _} = arguments, source), do: Conditions.check(arguments, source)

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
    path = for {node, _} <- context.nodes, node.name != "execute", do: node.name
    literals = for {%{type: :literal, name: n}, _} <- context.nodes, n != "execute", do: n
    {last, _} = List.last(context.nodes)
    forked = forked or last.fork
    arguments = Map.new(context.arguments, fn {name, {value, _range}} -> {name, value} end)

    case step(path, literals, arguments, sources, forked) do
      # Too many: silent after a fork, as any failure there.
      {:limit, limit} ->
        unless forked, do: Error.fail!("command.forkLimit", [limit])
        {[], forked}

      sources ->
        sources(child, sources, forked)
    end
  end

  defp step(["on", relation], _literals, _arguments, sources, _forked),
    do: bounded(Relations.follow(relation, sources), GameRules.get(:max_command_forks))

  defp step(path, literals, arguments, sources, forked) do
    limit = GameRules.get(:max_command_forks)

    Enum.reduce_while(sources, {[], 0}, fn source, {made, count} ->
      more =
        try do
          modify(path, literals, arguments, source)
        catch
          {:command_syntax, _} when forked -> []
        end

      count = count + length(more)

      if count >= limit,
        do: {:halt, {:limit, limit}},
        else: {:cont, {Enum.reverse(more, made), count}}
    end)
    |> case do
      {:limit, _} = limited -> limited
      {made, _count} -> Enum.reverse(made)
    end
  end

  defp bounded(sources, limit),
    do: if(length(sources) >= limit, do: {:limit, limit}, else: sources)

  defp modify(["run"], _literals, _arguments, source), do: [source]

  defp modify(["in" | _], _literals, %{"dimension" => id}, source),
    do: [%{source | dimension: Conditions.dimension!(id)}]

  defp modify(["positioned", "pos"], _literals, %{"pos" => pos}, source),
    do: [%{source | position: Source.position(source, pos), anchor: :feet}]

  defp modify(["positioned", "as" | _], _literals, %{"targets" => selector}, source),
    do: for(e <- Targets.entities(source, selector), do: %{source | position: at(e)})

  defp modify(["positioned", "over" | _], _literals, %{"heightmap" => type}, source) do
    {x, _, z} = source.position

    case View.height(View.new(source.dimension), floor(x), floor(z), type) do
      {:ok, height} -> [%{source | position: {x, height * 1.0, z}}]
      :error -> Error.fail!("argument.pos.unloaded")
    end
  end

  defp modify(["rotated", "rot"], _literals, %{"rot" => rotation}, source),
    do: [%{source | rotation: Coordinates.rotation_of(rotation, source.rotation)}]

  defp modify(["rotated", "as" | _], _literals, %{"targets" => selector}, source),
    do: for(e <- Targets.entities(source, selector), do: %{source | rotation: {e.yaw, e.pitch}})

  defp modify(["facing", "pos"], _literals, %{"pos" => pos}, source),
    do: [facing(source, Source.position(source, pos))]

  defp modify(["facing", "entity" | _], _literals, arguments, source) do
    for e <- Targets.entities(source, arguments["targets"]),
        do: facing(source, Source.anchored(at(e), e, arguments["anchor"]))
  end

  defp modify(["align" | _], _literals, %{"axes" => axes}, source) do
    {x, y, z} = source.position
    align = fn axis, value -> if axis in axes, do: floor(value) * 1.0, else: value end
    [%{source | position: {align.(:x, x), align.(:y, y), align.(:z, z)}}]
  end

  defp modify(["anchored" | _], _literals, %{"anchor" => anchor}, source),
    do: [%{source | anchor: anchor}]

  defp modify(["at" | _], _literals, %{"targets" => selector}, source) do
    for e <- Targets.entities(source, selector) do
      %{
        source
        | position: at(e),
          rotation: {e.yaw, e.pitch},
          dimension: Map.get(e, :dimension, :overworld)
      }
    end
  end

  defp modify(["as" | _], _literals, %{"targets" => selector}, source),
    do: for(e <- Targets.entities(source, selector), do: Source.with_entity(source, e))

  defp modify(["summon" | _], _literals, %{"entity" => type}, source),
    do: [Source.with_entity(source, Entities.create!(source, type, source.position, nil))]

  defp modify(["store", kind, "score" | _], _literals, arguments, source) do
    holders = ScoreHolders.all(source, arguments["targets"])
    objective = Valimc.Commands.Scoreboard.objective!(arguments["objective"])

    [
      stored(source, kind, fn value ->
        Scoreboard.run(:set_scores, [holders, objective.name, value])
      end)
    ]
  end

  defp modify(["store", kind, "bossbar" | _], literals, %{"id" => id}, source) do
    BossBars.bar!(id)
    field = if List.last(literals) == "max", do: :max, else: :value
    # A bar the command took away is no longer written.
    [stored(source, kind, &World.BossBars.set(id, field, &1))]
  end

  defp modify(["store" | _], ["store", kind, place, number], arguments, source) do
    access = DataAccess.at(place, arguments["target"], source)
    %{"path" => path, "scale" => scale} = arguments

    # What cannot be stored is not, silently.
    [
      stored(source, kind, fn value ->
        try do
          DataAccess.change!(access, &NbtPath.set(path, &1, number(number, value * scale)))
        catch
          {:command_syntax, _} -> :ok
        end
      end)
    ]
  end

  defp modify([expected | _], literals, arguments, source) when expected in ["if", "unless"],
    do: if(Conditions.holds?(literals, arguments, source), do: [source], else: [])

  defp at(entity), do: {entity.x, entity.y, entity.z}

  defp facing(source, to) do
    from = Source.anchored(source.position, Source.entity(source), source.anchor)
    %{source | rotation: Source.facing(from, to)}
  end

  # `store result|success`: what `write` is called with once the command has run.
  defp stored(source, kind, write) do
    Source.with_callback(source, fn success, result ->
      write.(if(kind == "result", do: result, else: if(success, do: 1, else: 0)))
    end)
  end

  # Java's casts of a double: to an int or long held to its range, then cut
  # to the bits of a short or byte.
  defp number("double", value), do: NBT.double(value)
  defp number("float", value), do: NBT.float(Float32.round(value))
  defp number("long", value), do: {:long, held(value, 63)}
  defp number("int", value), do: {:int, held(value, 31)}

  defp number("short", value) do
    <<_::16, short::signed-16>> = <<held(value, 31)::32>>
    {:short, short}
  end

  defp number("byte", value) do
    <<_::24, byte::signed-8>> = <<held(value, 31)::32>>
    {:byte, byte}
  end

  defp held(value, bits) do
    limit = Integer.pow(2, bits)
    value |> trunc() |> max(-limit) |> min(limit - 1)
  end
end
