defmodule Valimc.Commands.LootData.Floats do
  @moduledoc """
  Java's `float` arithmetic with its infinities and NaN, which Erlang's floats
  have not: `:infinity`, `:neg_infinity` and `:nan`. Every result is rounded to 32
  bits.
  """
  import Kernel, except: [round: 1, max: 2, min: 2, abs: 1, to_string: 1]
  alias Valimc.Data.Float32

  def round(:nan), do: :nan
  def round(value), do: Float32.round_or_infinity(value)

  def finite?(value), do: is_number(value)

  @doc "`Float.toString`"
  def to_string(:infinity), do: "Infinity"
  def to_string(:neg_infinity), do: "-Infinity"
  def to_string(:nan), do: "NaN"
  def to_string(value), do: Valimc.Text.Number.java(value, 32)

  def add(a, b) when is_number(a) and is_number(b), do: round(a + b)
  def add(:nan, _), do: :nan
  def add(_, :nan), do: :nan
  def add(:infinity, :neg_infinity), do: :nan
  def add(:neg_infinity, :infinity), do: :nan
  def add(a, _) when is_atom(a), do: a
  def add(_, b), do: b

  def sub(a, b), do: add(a, negate(b))

  def negate(:infinity), do: :neg_infinity
  def negate(:neg_infinity), do: :infinity
  def negate(:nan), do: :nan
  def negate(value), do: -value

  def mul(a, b) when is_number(a) and is_number(b), do: round(a * b)
  def mul(:nan, _), do: :nan
  def mul(_, :nan), do: :nan
  def mul(a, b), do: if(sign(a) * sign(b) == 0, do: :nan, else: infinity(sign(a) * sign(b)))

  def divide(a, b) when is_number(a) and is_number(b) and b != 0, do: round(a / b)
  def divide(:nan, _), do: :nan
  def divide(_, :nan), do: :nan
  def divide(a, b) when is_number(a) and is_atom(b), do: 0.0
  def divide(a, b) when is_atom(a) and is_atom(b), do: :nan
  def divide(a, b) when is_atom(a), do: infinity(sign(a) * zero_sign(b))
  def divide(a, _zero) when a == 0, do: :nan
  def divide(a, zero), do: infinity(sign(a) * zero_sign(zero))

  @doc "`a % b`."
  def mod(a, b) when is_number(a) and is_number(b) and b != 0, do: round(:math.fmod(a, b))
  def mod(a, b) when is_number(a) and b in [:infinity, :neg_infinity], do: a
  def mod(_, _), do: :nan

  @doc "`Math.pow`, but for 0 to the power of 0, which the callers settle."
  def pow(_, b) when b == 0, do: 1.0
  def pow(a, b) when a == :nan or b == :nan, do: :nan

  def pow(a, b) when is_number(a) and is_number(b) do
    cond do
      a == 0 and b < 0 -> infinity(if odd?(b), do: zero_sign(a), else: 1)
      a < 0 and trunc(b) != b -> :nan
      true -> a |> :math.pow(b) |> round()
    end
  rescue
    # Past even a double.
    ArithmeticError -> infinity(if a < 0 and odd?(b), do: -1, else: 1)
  end

  def pow(a, b) when is_atom(b) do
    size = if is_atom(a), do: 2, else: Kernel.abs(a)

    cond do
      size == 1 -> :nan
      size > 1 == (b == :infinity) -> :infinity
      true -> 0.0
    end
  end

  def pow(:infinity, b), do: if(b > 0, do: :infinity, else: 0.0)

  def pow(:neg_infinity, b),
    do: if(b > 0, do: infinity(if(odd?(b), do: -1, else: 1)), else: 0.0)

  defp odd?(b), do: trunc(b) == b and rem(trunc(b), 2) != 0

  def sqrt(:infinity), do: :infinity
  def sqrt(value) when is_atom(value), do: :nan
  def sqrt(value), do: if(value < 0, do: :nan, else: round(:math.sqrt(value)))

  def abs(:neg_infinity), do: :infinity
  def abs(value) when is_atom(value), do: value
  def abs(value), do: Kernel.abs(value)

  @doc "`Math.max` and `Math.min`."
  def max(a, b), do: if(:nan in [a, b], do: :nan, else: if(less?(a, b), do: b, else: a))
  def min(a, b), do: if(:nan in [a, b], do: :nan, else: if(less?(b, a), do: b, else: a))

  @doc "Whether `a < b`; never with a NaN."
  def less?(a, b), do: a != :nan and b != :nan and order(a) < order(b)

  @doc "`value` as an int as `(int) value` cuts one off, or what `cut` makes of a finite one."
  def int(value, cut \\ &trunc/1)
  def int(:nan, _cut), do: 0
  def int(:infinity, _cut), do: 2_147_483_647
  def int(:neg_infinity, _cut), do: -2_147_483_648

  def int(value, cut),
    do: value |> cut.() |> Kernel.max(-2_147_483_648) |> Kernel.min(2_147_483_647)

  # Infinities beyond every float, in the order of numbers.
  defp order(:infinity), do: 1.0e300
  defp order(:neg_infinity), do: -1.0e300
  defp order(value), do: value

  defp sign(:infinity), do: 1
  defp sign(:neg_infinity), do: -1
  defp sign(value) when value > 0, do: 1
  defp sign(value) when value < 0, do: -1
  defp sign(_value), do: 0

  defp zero_sign(value), do: if(match?(<<1::1, _::63>>, <<value::float-64>>), do: -1, else: 1)

  defp infinity(sign) when sign > 0, do: :infinity
  defp infinity(_sign), do: :neg_infinity
end
