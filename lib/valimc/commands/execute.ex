defmodule Valimc.Commands.Execute do
  @moduledoc """
  `/execute` (`ExecuteCommand`, VMC-083, VMC-052b, VMC-053q3). Each modifier
  changes the command source: `in` its dimension, `positioned` its position,
  `at` an entity's position, rotation and dimension, `rotated` and `facing`
  its rotation, `align` and `anchored` where it stands, `as`, `on` and
  `summon` the entity it runs as; a selector or relation forks it once per
  entity, none running nothing, and a condition (`Commands.Conditions`) keeps
  or drops it. `store` writes the command's result or success once it has run
  (`Source.with_callback/2`). `Valimc.Commands.Engine` takes the modifiers of a
  line one by one and runs what they lead to; a condition can also end the
  command (`check/2`).

  A step may make fewer sources than the `max_command_forks` rule; more end the
  command with `command.forkLimit`, as vanilla bounds it.
  """
  alias Valimc.Commands.Parser.Coordinates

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
      for(
        expected <- ~w(if unless),
        path <- [~w(function name) | Conditions.paths()],
        do: ["execute", expected | path]
      )
  end

  @doc "A condition that ends the command."
  def check(arguments, source), do: Conditions.check(arguments, source)

  @doc """
  The sources one modifier makes of `sources`: `{:ok, sources}`, or the error
  that ends the command. Behind a fork a source's failure is silent and only
  drops the source.
  """
  def step({:modify, path, literals, arguments, _fork}, sources, forked) do
    limit = GameRules.get(:max_command_forks)

    case Error.catching(fn -> made(path, literals, arguments, sources, forked, limit) end) do
      {:ok, :limit} -> {:error, Error.new("command.forkLimit", [limit])}
      made -> made
    end
  end

  defp made(["on", relation], _literals, _arguments, sources, _forked, limit) do
    sources = Relations.follow(relation, sources)
    if length(sources) >= limit, do: :limit, else: sources
  end

  defp made(path, literals, arguments, sources, forked, limit) do
    Enum.reduce_while(sources, {[], 0}, fn source, {made, count} ->
      more =
        try do
          modify(path, literals, arguments, source)
        catch
          {:command_syntax, _} when forked -> []
        end

      count = count + length(more)
      if count >= limit, do: {:halt, :limit}, else: {:cont, {Enum.reverse(more, made), count}}
    end)
    |> case do
      :limit -> :limit
      {made, _count} -> Enum.reverse(made)
    end
  end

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
