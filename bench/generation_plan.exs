# What the generation scheduler's planning costs (VMC-100): `Frontier` alone, with jobs that end at
# once, for players standing apart. No server, no terrain.
#
#     MIX_ENV=bench mix run --no-start bench/generation_plan.exs [PLAYERS] [RADIUS] [CHUNKS]
#
# Prints per finished chunk the time in each call, and a digest of the jobs in the order they
# started: a change made for speed alone keeps it.
alias Valimc.Worldgen.Frontier

[players, radius, chunks] =
  Enum.zip_with([System.argv() ++ [nil, nil, nil], ["100", "8", "600"]], fn [a, b] ->
    String.to_integer(a || b)
  end)

side = ceil(:math.sqrt(players))
centers = for i <- 0..(players - 1), do: {25 * rem(i, side), 25 * div(i, side)}

wanted =
  for {cx, cz} <- centers,
      dx <- -radius..radius,
      dz <- -radius..radius,
      uniq: true,
      do: {cx + dx, cz + dz}

sections =
  Enum.group_by(wanted, fn {x, z} -> {Integer.floor_div(x, 8), Integer.floor_div(z, 8)} end)

defmodule Plan do
  def timed(times, key, fun) do
    started = System.monotonic_time(:nanosecond)
    result = fun.()
    spent = System.monotonic_time(:nanosecond) - started
    {result, Map.update(times, key, {spent, 1}, fn {t, n} -> {t + spent, n + 1} end)}
  end

  # As the scheduler: one result at a time, then what can start.
  def run(_f, _running, _sections, 0, times, order), do: {times, order}

  def run(f, running, sections, left, times, order) do
    free = 11 - :queue.len(running)
    {{jobs, f}, times} = timed(times, :next, fn -> Frontier.next(f, free, max(free - 1, 0)) end)
    order = Enum.reduce(jobs, order, &[{&1.kind, &1.chunk} | &2])
    running = Enum.reduce(jobs, running, &:queue.in/2)
    {{:value, job}, running} = :queue.out(running)

    result =
      case job.kind do
        :terrain -> {:ok, make_ref()}
        :decorate -> :ok
        _ -> {:ok, :full}
      end

    {{f, events}, times} = timed(times, :done, fn -> Frontier.done(f, job.ref, result) end)

    {f, sections, times} =
      for {:full, requesters, chunk, _} <- events,
          key <- requesters,
          reduce: {f, sections, times} do
        {f, sections, times} ->
          rest = Map.delete(sections[key], chunk)
          {f, times} = timed(times, :want, fn -> Frontier.want(f, key, rest) end)
          {f, times} = timed(times, :handed_over, fn -> Frontier.handed_over(f, [chunk]) end)
          {f, Map.put(sections, key, rest), times}
      end

    run(f, running, sections, left - length(events), times, order)
  end
end

f = %Frontier{kind: :noise}

{f, times} =
  Plan.timed(%{}, :focus, fn ->
    centers
    |> Enum.with_index()
    |> Enum.reduce(f, fn {c, i}, f -> Frontier.focus(f, i, c, nil) end)
  end)

sections = Map.new(sections, fn {key, chunks} -> {key, Map.new(chunks, &{&1, false})} end)

{f, times} =
  Enum.reduce(sections, {f, times}, fn {key, wants}, {f, times} ->
    Plan.timed(times, :first_want, fn -> Frontier.want(f, key, wants) end)
  end)

f = Frontier.Goals.rescore(f)

# Every player walks a chunk on, one after the other, and the goals are ranked again each time.
{_, times} =
  for {{x, z}, i} <- Enum.with_index(centers), reduce: {f, times} do
    {f, times} ->
      f = Frontier.focus(f, i, {x + 1, z}, {1.0, 0.0})
      Plan.timed(times, :step, fn -> Frontier.Goals.rescore(f) end)
  end

{times, order} = Plan.run(f, :queue.new(), sections, chunks, times, [])

IO.puts(
  "#{players} players, #{length(wanted)} chunks wanted, #{length(order)} jobs for #{chunks} chunks"
)

for {key, {ns, calls}} <- Enum.sort_by(times, &(-elem(elem(&1, 1), 0))) do
  :io.format("  ~-12s ~9.2f ms in all ~7b calls ~9.1f µs each ~8.1f µs a chunk~n", [
    key,
    ns / 1.0e6,
    calls,
    ns / calls / 1000,
    ns / chunks / 1000
  ])
end

IO.puts("  order #{order |> Enum.reverse() |> :erlang.phash2() |> Integer.to_string(16)}")
