defmodule Valimc.Commands.Compute do
  @moduledoc """
  Numbers a command asks of a number provider (VMC-053r5), a pack's by its name or one
  written in the command: `/compute` (`ComputeCommand`) and `/data modify … compute`.
  `Valimc.Commands.LootData.Numbers` evaluates them, of the source and its place, and of a
  block or an entity that the command names (`LootContextSources`).
  """
  alias Valimc.Blocks.BlockEntityTypes, as: Types
  alias Valimc.Commands.{Feedback, SlotWork, Source, Targets}
  alias Valimc.Commands.LootData.Numbers
  alias Valimc.Text.JavaFloat, as: Floats
  alias Valimc.Data.NBT
  alias Valimc.Text
  alias Valimc.Text.Error
  alias Valimc.World.BoxEdit

  @doc "`/compute default|block|entity … float|integer <provider>`."
  def compute(%{:literals => from, "provider" => provider} = arguments, source) do
    case evaluate(from, arguments, source, &Numbers.exact_float/2, &Numbers.exact_int/2) do
      {:error, value} ->
        {key, named} = message(provider, "invalid")
        Error.fail!(key, named ++ [value])

      {:ok, value} when is_integer(value) ->
        answer(source, provider, value, value)

      {:ok, value} ->
        scaled = Floats.mul(value, Map.get(arguments, "scale", 1.0))
        answer(source, provider, value, Floats.int(scaled, &floor/1))
    end
  end

  defp answer(source, provider, value, result) do
    # Java compares the two as floats.
    exact = is_integer(value) or Floats.round(result * 1.0) == value
    {key, named} = message(provider, if(exact, do: "exact", else: "rounded"))
    numbers = if exact, do: [result], else: [{:float, value}, result]
    Feedback.success(source, Text.translatable(key, named ++ numbers), false)
    result
  end

  defp message({:ref, _, id}, what), do: {"commands.compute.result.named.#{what}", [id]}
  defp message(_, what), do: {"commands.compute.result.unnamed.#{what}", []}

  @doc "The number of `/data modify … compute`, as a tag."
  def tag(from, arguments, source) do
    case evaluate(from, arguments, source, &Numbers.float/2, &Numbers.int/2) do
      value when is_integer(value) -> {:int, value}
      value -> NBT.float(value)
    end
  end

  defp evaluate(from, %{"provider" => provider} = arguments, source, float, int) do
    context = Map.merge(SlotWork.context(source), asked(from, arguments, source))
    ask = if List.last(from) == "float", do: float, else: int
    {value, _random} = SlotWork.evaluate(fn -> ask.(provider, context) end)
    value
  end

  # What the command names beside its source.
  defp asked(["default", _], _arguments, _source), do: %{}

  defp asked(["block", _], %{"computePos" => at}, source) do
    position = Source.block_loaded!(source, at)

    with {:ok, %{^position => state}} <- BoxEdit.read(source.dimension, position, position),
         {:ok, data} <- BoxEdit.data(source.dimension, [position]) do
      kind = Types.type_id(state)
      tag = data[position]
      block_entity = if kind && tag, do: {Types.type_name(kind), tag}
      %{block_state: state, block_entity: block_entity}
    else
      _ -> Error.fail!("argument.pos.unloaded")
    end
  end

  defp asked(["entity", _], %{"computeTarget" => selector}, source) do
    target = Targets.single_any(source, selector)
    %{entities: Map.put(SlotWork.context(source).entities, "target_entity", target)}
  end
end
