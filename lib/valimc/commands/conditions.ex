defmodule Valimc.Commands.Conditions do
  @moduledoc """
  What `/execute if|unless` asks (`ExecuteCommand.addConditionals`): a block, a
  biome, a loaded chunk, a dimension, scores, two boxes of blocks, entities, a
  stopwatch or data (VMC-052b, VMC-053q3), items or slots (VMC-053q5), a
  predicate (VMC-053r3).

  `test/3` answers with a boolean or, where vanilla counts, `{:count, n}`,
  true above none; two boxes that are alike are `{:alike, n}`, true whatever
  their count. `check/2` is the condition ending a command, with its message.
  """
  alias Valimc.Commands.{DataAccess, Feedback, Predicates, ScoreHolders, Slots, SlotWork}
  alias Valimc.Commands.{Source, Targets}
  alias Valimc.Commands.LootData.Stacks
  alias Valimc.Commands.Parser.ItemPredicate
  alias Valimc.Commands.Scoreboard, as: ScoreCommands
  alias Valimc.Data.{Blocks, Grid}
  alias Valimc.Protocol.Data, as: Registry
  alias Valimc.Text
  alias Valimc.Text.{Error, NbtPath, Range}
  alias Valimc.World.{BoxEdit, Dimension, Region, Scoreboard, Stopwatches, View}

  # The most blocks a box to compare may hold.
  @max_blocks 32_768

  @doc "The vanilla paths below `if` and `unless` ValiMC runs."
  def paths do
    [
      ~w(block pos block),
      ~w(biome pos biome),
      ~w(loaded pos),
      ~w(dimension dimension),
      ~w(blocks start end destination all),
      ~w(blocks start end destination masked),
      ~w(entity entities),
      ~w(predicate predicate),
      ~w(stopwatch id range),
      ~w(score target targetObjective matches range)
    ] ++
      for(kind <- ~w(entity block storage), do: ["data", kind, "source", "path"]) ++
      for(kind <- ~w(entity block), do: ["items", kind, "source", "slots", "item_predicate"]) ++
      for(kind <- ~w(entity block), do: ["slots", kind, "source", "slots"]) ++
      for(
        compare <- ~w(= < <= > >=),
        do: ["score", "target", "targetObjective", compare, "source", "sourceObjective"]
      )
  end

  @doc "Whether the condition of `literals` (`if` or `unless` first) holds for `source`."
  def holds?([expected | test], arguments, source) do
    holds =
      case test(test, arguments, source) do
        {:count, n} -> n > 0
        {:alike, _} -> true
        other -> other
      end

    holds == (expected == "if")
  end

  @doc "A condition that ends the command: its result, with vanilla's message."
  def check(%{literals: ["if" | test]} = arguments, source) do
    case test(test, arguments, source) do
      true -> pass(source)
      {:alike, n} -> pass(source, n)
      {:count, n} when n > 0 -> pass(source, n)
      _ -> Error.fail!("commands.execute.conditional.fail")
    end
  end

  def check(%{literals: ["unless" | test]} = arguments, source) do
    case test(test, arguments, source) do
      false -> pass(source)
      {:count, 0} -> pass(source)
      {_, n} -> Error.fail!("commands.execute.conditional.fail_count", [n])
      true -> Error.fail!("commands.execute.conditional.fail")
    end
  end

  defp pass(source) do
    Feedback.success(source, Text.translatable("commands.execute.conditional.pass"), false)
    1
  end

  defp pass(source, n) do
    Feedback.success(
      source,
      Text.translatable("commands.execute.conditional.pass_count", [n]),
      false
    )

    n
  end

  @doc "The condition's answer."
  def test(["block"], %{"pos" => pos, "block" => predicate}, source) do
    cell = Source.block_loaded!(source, pos)
    {:ok, current} = Valimc.Commands.World.read!(source, {cell, cell})
    Valimc.Commands.World.matching(source, predicate, [cell], current) != []
  end

  def test(["biome"], %{"pos" => pos, "biome" => biome}, source) do
    cell = Source.block_loaded!(source, pos)

    with {:ok, id} <- View.biome(View.new(source.dimension), cell) do
      case biome do
        {:resource, name} -> Registry.registry_id("minecraft:worldgen/biome", name) == id
        {:tag, _, members} -> id in members
      end
    else
      _ -> Error.fail!("argument.pos.unloaded")
    end
  end

  # A chunk that ticks its entities.
  def test(["loaded"], %{"pos" => pos}, source) do
    {x, _, z} = Source.block_pos(source, pos)
    chunk = Grid.chunk_key(x, z)

    with {:ok, owner} <- Source.owner(source, Grid.region_key(chunk)),
         {:ok, ticks} <- Region.ticks_chunk(owner, chunk),
         do: ticks,
         else: (_ -> false)
  end

  def test(["dimension"], %{"dimension" => id}, source), do: dimension!(id) == source.dimension

  def test(["blocks", mode], arguments, source) do
    [start, stop, destination] =
      for name <- ~w(start end destination), do: Source.block_loaded!(source, arguments[name])

    alike(source, start, stop, destination, mode == "masked")
  end

  def test(["entity"], %{"entities" => selector}, source),
    do: {:count, length(Targets.entities(source, selector))}

  # A pack's, or one written here (VMC-053r3).
  def test(["predicate"], %{"predicate" => predicate}, source),
    do:
      Predicates.holds?(predicate, %{
        entity: Source.entity(source),
        origin: source.position,
        dimension: source.dimension
      })

  def test(["stopwatch"], %{"id" => id, "range" => range}, source) when source != nil do
    elapsed =
      Stopwatches.elapsed(id) || Error.fail!("commands.stopwatch.does_not_exist", [id])

    Range.matches?(range, elapsed / 1000.0)
  end

  def test(["data", kind], %{"source" => target, "path" => path}, source) do
    tag = DataAccess.read!(DataAccess.at(kind, target, source))
    {:count, NbtPath.count(path, tag)}
  end

  # The items that match, and the slots there are (VMC-053q5).
  def test(["items", kind], %{"item_predicate" => predicate} = arguments, source) do
    counts =
      for stack <- held(kind, arguments, source),
          stack != nil and ItemPredicate.matches?(predicate, stack),
          do: stack.count

    {:count, Enum.sum(counts)}
  end

  def test(["slots", kind], arguments, source),
    do: {:count, length(held(kind, arguments, source))}

  # `checkScore`: a holder without the score matches nothing.
  def test(["score", "matches"], %{"range" => range} = arguments, source) do
    value = score(arguments["target"], arguments["targetObjective"], source)
    value != nil and Range.matches?(range, value)
  end

  def test(["score", compare], arguments, source) do
    value = score(arguments["target"], arguments["targetObjective"], source)
    other = score(arguments["source"], arguments["sourceObjective"], source)
    value != nil and other != nil and compare(compare, value, other)
  end

  defp held(kind, %{"source" => target, "slots" => {_, slots}}, source) when is_list(slots),
    do: kind |> Slots.at(target, source) |> Slots.read(slots)

  # The slots a slot source names (VMC-053r4a).
  defp held(kind, %{"source" => target, "slots" => {_, slots}}, source) do
    access = Slots.at(kind, target, source)
    {items, _random} = SlotWork.evaluate(fn -> SlotWork.items(slots, access, source) end)
    Enum.map(items, &Stacks.present/1)
  end

  @doc "The dimension `id` names, or `argument.dimension.invalid`."
  def dimension!(id) do
    case Dimension.parse(id) do
      {:ok, dimension} -> dimension
      :error -> Error.fail!("argument.dimension.invalid", [id])
    end
  end

  defp score(target, objective, source) do
    holder = ScoreHolders.one(source, target)
    objective = ScoreCommands.objective!(objective)
    with %{value: value} <- Scoreboard.score(holder.name, objective.name), do: value
  end

  defp compare("=", a, b), do: a == b
  defp compare("<", a, b), do: a < b
  defp compare("<=", a, b), do: a <= b
  defp compare(">", a, b), do: a > b
  defp compare(">=", a, b), do: a >= b

  # `checkRegions`: the box from corner to corner against the one of its size
  # at `destination`, block entities with what they hold; `masked` skips air.
  defp alike(source, {ax, ay, az}, {bx, by, bz}, {dx, dy, dz}, masked) do
    {x0, y0, z0} = min = {min(ax, bx), min(ay, by), min(az, bz)}
    {x1, y1, z1} = max = {max(ax, bx), max(ay, by), max(az, bz)}
    volume = (x1 - x0 + 1) * (y1 - y0 + 1) * (z1 - z0 + 1)

    if volume > @max_blocks,
      do: Error.fail!("commands.execute.blocks.toobig", [@max_blocks, {:long, volume}])

    offset = fn {x, y, z} -> {x + dx - x0, y + dy - y0, z + dz - z0} end
    from = states(source, min, max)
    to = states(source, offset.(min), offset.(max))
    air = Blocks.default_state("air")
    cells = for {cell, state} <- from, not (masked and state == air), do: {cell, state}

    if Enum.all?(cells, fn {cell, state} -> to[offset.(cell)] == state end) and
         same_data?(source, cells, offset),
       do: {:alike, length(cells)},
       else: false
  end

  # Nothing is the same as what lies outside the world.
  defp states(source, {x0, y0, z0}, {x1, y1, z1}) do
    {min_y, height} = Dimension.bounds(source.dimension)
    {low, high} = {max(y0, min_y), min(y1, min_y + height - 1)}

    if low > high do
      %{}
    else
      {:ok, states} = Valimc.Commands.World.read!(source, {{x0, low, z0}, {x1, high, z1}})
      states
    end
  end

  defp same_data?(source, cells, offset) do
    holding =
      for {cell, state} <- cells,
          Valimc.Blocks.BlockEntityTypes.type_id(state) != nil,
          do: cell

    with {:ok, from} <- BoxEdit.data(source.dimension, holding),
         {:ok, to} <- BoxEdit.data(source.dimension, Enum.map(holding, offset)) do
      Enum.all?(holding, &(own(from[&1]) == own(to[offset.(&1)])))
    else
      _ -> Error.fail!("argument.pos.unloaded")
    end
  end

  defp own({:compound, fields}), do: Map.drop(fields, ~w(id x y z))
  defp own(nil), do: nil
end
