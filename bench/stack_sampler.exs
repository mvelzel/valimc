# The time in each function of one process, by sampling its stack; the benches
# of one group use it (`bench/group_tick.exs`, `bench/crowd.exs`).
defmodule Bench.StackSampler do
  @doc """
  Samples the stack of `pid` while `fun` runs: `{its result, samples}`, a
  sample `{weight, stack}`. A running process answers where it next yields, a
  native call at once, so a sample weighs the time since the one before
  (`:status`), the reductions since (`:reductions`), which are the same on a slow
  core, or how much the heap grew in it (`:garbage_collection_info`).
  A server's samples while it has no message are left out; those where it waits
  for another process stay.
  """
  def during(pid, by, fun) do
    :erlang.system_flag(:backtrace_depth, 60)
    sampler = spawn_link(fn -> loop(pid, by, nil, []) end)
    result = fun.()
    send(sampler, {:stop, self()})

    receive do
      {:samples, samples} -> {result, samples}
    end
  end

  defp loop(pid, by, last, samples) do
    receive do
      {:stop, from} -> send(from, {:samples, samples})
    after
      0 ->
        case Process.info(pid, [:current_stacktrace, by]) do
          [{:current_stacktrace, stack}, {^by, at}] ->
            at = mark(by, at)

            samples =
              if idle?(stack),
                do: samples,
                else: [{grown(by, last, at), Enum.map(stack, &name/1)} | samples]

            loop(pid, by, at, samples)

          nil ->
            loop(pid, by, last, samples)
        end
    end
  end

  defp idle?([{:gen_server, name, _, _} | _]) when name in [:loop, :loop_hibernate], do: true
  defp idle?(_stack), do: false

  defp mark(:status, _), do: System.monotonic_time(:nanosecond)
  defp mark(:reductions, count), do: count
  defp mark(:garbage_collection_info, info), do: 8 * (info[:heap_size] + info[:mbuf_size])

  # A heap smaller than before was collected: what grew since is not known.
  defp grown(_by, nil, _at), do: 0
  defp grown(by, last, at) when by in [:status, :reductions], do: at - last
  defp grown(:garbage_collection_info, last, at), do: max(at - last, 0)

  defp name({module, name, arity, at}),
    do: {"#{inspect(module)}.#{name}/#{arity}", at[:line] || 0}

  @doc "Prints the first `rows` of each view of `samples`, which together are `of` `unit`."
  def print(samples, of, unit, rows) do
    for {title, key, by} <- [
          {"own time", &elem(&1, 0), 1},
          {"in all", &elem(&1, 0), 0},
          {"lines", &"#{elem(&1, 0)}:#{elem(&1, 1)}", 0}
        ] do
      IO.puts("\n" <> title)

      samples
      |> shares(key)
      |> Enum.sort_by(&elem(&1, by), :desc)
      |> Enum.take(rows)
      |> Enum.each(fn {all, own, name} ->
        :io.format("~8.3f ~s ~8.3f own  ~ts~n", [all * of, unit, own * of, name])
      end)
    end
  end

  # The share of samples with `key` of a frame on the stack, in all and own.
  defp shares(samples, key) do
    total = weight(samples)
    own = weigh(for {weight, [top | _]} <- samples, do: {weight, key.(top)})

    all =
      weigh(
        for {weight, stack} <- samples,
            name <- stack |> Enum.map(key) |> Enum.uniq(),
            do: {weight, name}
      )

    for {name, count} <- all, do: {count / total, Map.get(own, name, 0) / total, name}
  end

  @doc "What `samples` weigh together."
  def weight(samples), do: samples |> Enum.map(&elem(&1, 0)) |> Enum.sum()

  defp weigh(rows),
    do: Enum.reduce(rows, %{}, fn {n, name}, sums -> Map.update(sums, name, n, &(&1 + n)) end)
end
