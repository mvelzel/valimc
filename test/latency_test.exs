defmodule Valimc.LatencyTest do
  use ExUnit.Case, async: true
  import Bitwise
  alias Valimc.Data.Latency

  test "every duration is in the bucket whose limit is the first to reach it" do
    for us <- Enum.concat([0..5_000, 59_000_000..59_000_100]) do
      n = Latency.bucket(us)
      assert us <= Latency.limit(n)
      assert n == 1 or us > Latency.limit(n - 1)
      assert Latency.limit(n) <= us * 1.25
    end

    assert Latency.bucket(-5) == 1
    assert Latency.bucket(1 <<< 40) == 104
  end

  test "percentiles are those of the time between two counts" do
    # Counters are shared with whatever plays meanwhile, so these are made here.
    none = Map.new(Latency.stages(), &{&1, List.duplicate(0, 104)})

    later = fn us ->
      counts = Enum.frequencies_by(us, &Latency.bucket/1)
      %{none | handled: for(n <- 1..104, do: Map.get(counts, n, 0))}
    end

    assert Latency.between(none, none) == %{}
    earlier = later.([900_000])
    assert Latency.between(earlier, earlier) == %{}

    assert %{handled: %{count: 100, p50: p50, p99: p99, max: max}} =
             Latency.between(earlier, later.([900_000 | Enum.map(1..100, &(&1 * 1000))]))

    assert_in_delta p50, 50, 13
    assert_in_delta p99, 99, 25
    assert_in_delta max, 100, 25
  end
end
