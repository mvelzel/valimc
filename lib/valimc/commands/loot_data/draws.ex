defmodule Valimc.Commands.LootData.Draws do
  @moduledoc """
  The random of one evaluation (`LootContext.getRandom`), kept in the process
  while `run/2` lasts: a number that fails half way has drawn all the same. It
  is a random sequence at `{lo, hi}` or a level's random as `{:legacy, state}`.

  It also counts the steps of the evaluation: a table of a pack may ask for two
  thousand million rolls, and is stopped with `{:refused, reason}` after `@most`.
  """
  alias Valimc.Data.{JavaRandom, Xoroshiro}

  @state {__MODULE__, :state}
  @steps {__MODULE__, :steps}
  @most 1_000_000

  @doc "What `fun` gives and the random after it: `{result, random}`."
  def run(random, fun) do
    Process.put(@state, random)
    Process.put(@steps, 0)
    result = fun.()
    {result, Process.get(@state)}
  after
    Process.delete(@state)
    Process.delete(@steps)
  end

  @doc "Counts a step that draws nothing."
  def step do
    steps = Process.get(@steps, 0) + 1
    if steps > @most, do: throw({:refused, "it takes too many steps"})
    Process.put(@steps, steps)
    :ok
  end

  @doc "`nextInt(bound)`."
  def int(bound), do: draw(&Xoroshiro.next_int(&1, bound), &JavaRandom.next_int(&1, bound))
  @doc "`nextFloat()`."
  def float, do: draw(&Xoroshiro.next_float/1, &JavaRandom.next_float/1)
  @doc "`nextBoolean()`."
  def boolean, do: draw(&Xoroshiro.next_boolean/1, &JavaRandom.next_boolean/1)

  @doc "`Mth.nextInt`: from `min` to `max`, both included, or `min` without a draw."
  def between(min, max) when min >= max, do: min
  # A range past an int has no bound to draw from.
  def between(min, max) when max - min + 1 > 0x7FFFFFFF,
    do: throw({:arithmetic, "Bound must be positive"})

  def between(min, max), do: int(max - min + 1) + min

  @doc "One of `list` (`Util.getRandomSafe`), nil without a draw for an empty one."
  def one_of([]), do: nil
  def one_of(list), do: Enum.at(list, int(length(list)))

  @doc "`Util.shuffle`."
  def shuffle(list) do
    size = length(list)
    array = list |> Enum.with_index() |> Map.new(fn {value, index} -> {index, value} end)

    array =
      Enum.reduce(size..2//-1, array, fn i, array ->
        to = int(i)
        %{^to => a} = array
        %{array | to => array[i - 1]} |> Map.put(i - 1, a)
      end)

    for i <- 0..(size - 1)//1, do: array[i]
  end

  @doc "What `fun` gives of the random, `{result, random}`, for draws made elsewhere."
  def outside(fun) do
    step()
    {result, random} = fun.(Process.get(@state))
    Process.put(@state, random)
    result
  end

  defp draw(sequence, legacy) do
    step()

    {value, random} =
      case Process.get(@state) do
        {:legacy, state} ->
          {value, state} = legacy.(state)
          {value, {:legacy, state}}

        state ->
          sequence.(state)
      end

    Process.put(@state, random)
    value
  end
end
