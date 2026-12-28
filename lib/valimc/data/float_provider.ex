defmodule Valimc.Data.FloatProvider do
  @moduledoc """
  Vanilla's `FloatProvider`s: `parse/1` reads one as JSON or data hold it, `sample/1` draws from
  what that gives.
  """

  def parse(value) when is_number(value), do: value * 1.0

  def parse(%{"type" => type} = shape) do
    case String.replace_prefix(type, "minecraft:", "") do
      "constant" ->
        parse(shape["value"])

      "uniform" ->
        {shape["min_inclusive"] * 1.0, shape["max_exclusive"] * 1.0}

      "clamped_normal" ->
        {:clamped_normal, for(key <- ~w(mean deviation min max), do: shape[key] * 1.0)}

      "trapezoid" ->
        {:trapezoid, for(key <- ~w(min max plateau), do: shape[key] * 1.0)}
    end
  end

  def sample({:clamped_normal, [mean, deviation, min, max]}),
    do: (mean + :rand.normal() * deviation) |> max(min) |> min(max)

  def sample({:trapezoid, [min, max, plateau]}) do
    side = (max - min - plateau) / 2.0
    min + :rand.uniform() * (max - min - side) + :rand.uniform() * side
  end

  def sample({min, max}), do: min + :rand.uniform() * (max - min)
  def sample(value), do: value
end
