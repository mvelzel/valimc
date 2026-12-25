defmodule Valimc.Data.Xoroshiro do
  @moduledoc """
  Vanilla's `XoroshiroRandomSource` for the few draws made outside native
  code. A random is its state `{lo, hi}`, as signed or unsigned longs.
  """
  import Bitwise

  @long (1 <<< 64) - 1
  @golden 0x9E3779B97F4A7C15
  @silver 0x6A09E667F3BCC909
  @int (1 <<< 32) - 1

  @doc "`new XoroshiroRandomSource(seed)`."
  def new(seed) do
    lo = bxor(seed &&& @long, @silver)
    {signed(mix(lo)), signed(mix(lo + @golden &&& @long))}
  end

  @doc "`random.forkPositional().at(x, y, z)`: the random of a position."
  def at(random, {x, y, z}) do
    {lo, random} = next(random)
    {hi, _} = next(random)
    seed = bxor(bxor(sign32(x * 3_129_871), z * 116_129_781), y)
    seed = signed(seed * seed * 42_317_861 + seed * 11 &&& @long) >>> 16
    {signed(bxor(seed &&& @long, lo)), signed(hi)}
  end

  defp sign32(value) do
    <<signed::signed-32>> = <<value::32>>
    signed
  end

  # `RandomSupport.mixStafford13`.
  defp mix(z) do
    z = bxor(z, z >>> 30) * 0xBF58476D1CE4E5B9 &&& @long
    z = bxor(z, z >>> 27) * 0x94D049BB133111EB &&& @long
    bxor(z, z >>> 31)
  end

  @doc "`nextInt()`, which only moves the random on."
  def skip(random), do: elem(next(random), 1)

  @doc "`nextInt(bound)`: `{value, random}`."
  def next_int(random, bound) when bound > 0 and bound <= 0x7FFFFFFF do
    {bits, random} = next(random)
    product = (bits &&& @int) * bound

    if (product &&& @int) < rem((1 <<< 32) - bound, bound),
      do: next_int(random, bound),
      else: {product >>> 32, random}
  end

  @doc "`nextFloat()`: the top 24 bits, `{value, random}`."
  def next_float(random) do
    {bits, random} = next(random)
    {(bits >>> 40) / 16_777_216, random}
  end

  @doc "`nextBoolean()`: the lowest bit."
  def next_boolean(random) do
    {bits, random} = next(random)
    {(bits &&& 1) == 1, random}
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
