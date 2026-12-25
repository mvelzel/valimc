defmodule Valimc.Data.Latency do
  @moduledoc """
  Where time goes between a client's packet and what it sees of it (VMC-056f): a
  histogram of durations for each stage, counted without locks where the stage ends.

  - `:handled`: from the connection passing a play packet on until its group has handled
    it: the wait behind the group's tick and other players, and the work itself. Every
    32nd packet of a connection is measured (`Valimc.Net.Link.forward_input/3`).
  - `:answered`: from there until the connection has the answer, which it writes at once.
  - `:written`: one write to a socket, encryption not counted.
  - `:view`: what a connection does each 50 ms to show its player the world.
  """
  import Bitwise

  @stages [:handled, :answered, :written, :view]
  # Four buckets to each doubling of the microseconds, up to a minute.
  @buckets 104

  def stages, do: @stages

  @doc "Create the counters; once, by the application."
  def init!,
    do:
      :persistent_term.put(
        __MODULE__,
        :counters.new(length(@stages) * @buckets, [:write_concurrency])
      )

  for {stage, index} <- Enum.with_index(@stages) do
    defp offset(unquote(stage)), do: unquote(index * @buckets)
  end

  def now, do: System.monotonic_time(:microsecond)

  @doc "Count that `stage` took from `started` until `ended` (`now/0`)."
  def record(stage, started, ended \\ now()),
    do:
      :counters.add(:persistent_term.get(__MODULE__), offset(stage) + bucket(ended - started), 1)

  @doc "The bucket, from 1, of a duration in microseconds."
  def bucket(us) when us < 4, do: max(us, 0) + 1

  def bucket(us) do
    # The highest bit, and the two after it.
    top = top_bit(us, 0)
    min((top - 1) * 4 + (us >>> (top - 2) &&& 3) + 1, @buckets)
  end

  @doc "The most microseconds that count in bucket `n`."
  def limit(n) when n <= 4, do: n - 1

  def limit(n) do
    top = div(n - 1, 4) + 1
    ((4 + rem(n - 1, 4) + 1) <<< (top - 2)) - 1
  end

  defp top_bit(n, bits) when n >= 65_536, do: top_bit(n >>> 16, bits + 16)
  defp top_bit(n, bits) when n >= 256, do: top_bit(n >>> 8, bits + 8)
  defp top_bit(n, bits) when n >= 2, do: top_bit(n >>> 1, bits + 1)
  defp top_bit(_n, bits), do: bits

  @doc "Every bucket's count since the start, by stage."
  def counts do
    counters = :persistent_term.get(__MODULE__)

    Map.new(@stages, fn stage ->
      {stage, for(n <- 1..@buckets, do: :counters.get(counters, offset(stage) + n))}
    end)
  end

  @doc """
  What was counted between two `counts/0`: `%{count, p50, p95, p99, max}` by stage, in
  milliseconds, each at most a quarter above the true one. A stage without any is absent.
  """
  def between(earlier, later) do
    for stage <- @stages,
        counts = Enum.zip_with(later[stage], earlier[stage], &(&1 - &2)),
        count = Enum.sum(counts),
        count > 0,
        into: %{} do
      at = fn share -> limit(reaching(counts, max(ceil(count * share), 1))) / 1000 end
      {stage, %{count: count, p50: at.(0.5), p95: at.(0.95), p99: at.(0.99), max: at.(1.0)}}
    end
  end

  defp reaching(counts, wanted) do
    Enum.reduce_while(counts, {0, 1}, fn count, {seen, n} ->
      if seen + count >= wanted, do: {:halt, n}, else: {:cont, {seen + count, n + 1}}
    end)
  end
end
