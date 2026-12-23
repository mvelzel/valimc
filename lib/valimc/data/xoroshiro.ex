defmodule Valimc.Data.Xoroshiro do
  @moduledoc """
  Vanilla's `XoroshiroRandomSource` for the few draws made outside native
  code. A random is its state `{lo, hi}`, as signed or unsigned longs.
  """
  import Bitwise

  @long (1 <<< 64) - 1
  @int (1 <<< 32) - 1

  @doc "`nextInt(bound)`: `{value, random}`."
  def next_int(random, bound) when bound > 0 and bound <= 0x7FFFFFFF do
    {bits, random} = next(random)
    product = (bits &&& @int) * bound

    if (product &&& @int) < rem((1 <<< 32) - bound, bound),
      do: next_int(random, bound),
      else: {product >>> 32, random}
  end

  # `Xoroshiro128PlusPlus.nextLong`, unsigned; the state as signed longs.
  defp next({lo, hi}) do
    {lo, hi} = {lo &&& @long, hi &&& @long}
    result = rotate(lo + hi &&& @long, 17) + lo &&& @long
    hi = bxor(hi, lo)
    lo = rotate(lo, 49) |> bxor(hi) |> bxor(hi <<< 21 &&& @long)
    {result, {signed(lo), signed(rotate(hi, 28))}}
  end

  defp rotate(value, by), do: (value <<< by ||| value >>> (64 - by)) &&& @long

  defp signed(value) do
    <<signed::signed-64>> = <<value::64>>
    signed
  end
end
