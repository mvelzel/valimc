# A felled forest (VMC-031d): one flat section (128 x 128 blocks) of 625 oaks
# five blocks apart, of which PACE lose their trunk each tick, stepped tick by
# tick until TICKS have run. Per tick: the time of the whole region tick; every
# hundred ticks the leaves left. The same ticks with the trunks standing are the
# baseline. With DROPS off no sapling or stick falls (`block_drops`), which
# tells the leaves' own cost from that of the items in the air. `cpu_ms` is the
# processor time the whole VM took, which a busy host does not stretch.
#   MIX_ENV=bench python3 scripts/heavy.py mix run --no-start bench/felled_forest.exs OUT.json [TICKS [PACE [on|off]]]
alias Valimc.Data.{Blocks, Grid}
alias Valimc.World
alias Valimc.World.Region

[output | rest] = System.argv()
ticks = String.to_integer(Enum.at(rest, 0, "2000"))
pace = String.to_integer(Enum.at(rest, 1, "1"))
drops = Enum.at(rest, 2, "on") == "on"
base = Path.join(System.tmp_dir!(), "valimc-felled-forest-#{System.unique_integer([:positive])}")

for {key, value} <- [
      world_path: base,
      port: 0,
      generator: :flat,
      region_ticks: :manual,
      console: false
    ],
    do: Application.put_env(:valimc, key, value)

{:ok, _} = Application.ensure_all_started(:valimc)
:rand.seed(:exsss, {31, 0, 3})
Valimc.World.GameRules.set(:block_drops, drops)

key = {500, 500}
{:ok, owner} = World.owner(Grid.section(:overworld, key, :section))
chunks = World.RegionGeneration.chunks_of(key)
:ok = Region.ticket(owner, key, :forced, chunks)

{x0, z0} = {500 * 128, 500 * 128}
log = Blocks.default_state("oak_log")
leaves = Blocks.state("oak_leaves", %{"distance" => "1"})

tree = fn x, z ->
  crown =
    for {y, r} <- [{67, 2}, {68, 2}, {69, 1}, {70, 1}], dx <- -r..r, dz <- -r..r, into: %{} do
      {{x + dx, y, z + dz}, leaves}
    end

  Map.merge(crown, Map.new(64..69, &{{x, &1, z}, log}))
end

trunks = for x <- 3..123//5, z <- 3..123//5, do: {x0 + x, z0 + z}

# A busy host may not answer an edit in time; it is then asked again.
set = fn edits, set ->
  {:ok, observed} = Region.observe_blocks(owner, Map.keys(edits))

  case Region.set_blocks(owner, observed.fence, edits) do
    {:ok, _} -> :ok
    {:error, {:retry, _}} -> set.(edits, set)
  end
end

for {x, z} <- trunks, do: set.(tree.(x, z), set)

step = fn ->
  {micros, {:ok, _}} = :timer.tc(fn -> Region.step(owner, 1) end)
  micros
end

crowns =
  for {x, z} <- trunks,
      {at, ^leaves} <- tree.(0, 0),
      do: {x + elem(at, 0), elem(at, 1), z + elem(at, 2)}

leaves_left = fn ->
  crowns
  |> Enum.chunk_every(128)
  |> Enum.map(fn part ->
    {:ok, %{blocks: blocks}} = Region.observe_blocks(owner, part)
    Enum.count(blocks, fn {_, state} -> Blocks.name(Blocks.block_id(state)) == "oak_leaves" end)
  end)
  |> Enum.sum()
end

for _ <- 1..200, do: step.()

cpu = fn work ->
  :erlang.statistics(:runtime)
  result = work.()
  {_, spent} = :erlang.statistics(:runtime)
  {result, spent}
end

{quiet, quiet_cpu} = cpu.(fn -> for _ <- 1..400, do: step.() end)
standing = leaves_left.()

air = Blocks.default_state("air")

fell = fn part ->
  for trees <- Enum.chunk_every(part, 16),
      do: set.(for({x, z} <- trees, y <- 64..69, into: %{}, do: {{x, y, z}, air}), set)
end

# The trunks go in the time between two ticks, which counts for the next one.
{decaying, _} =
  Enum.map_reduce(1..ticks, {standing, Enum.chunk_every(trunks, pace)}, fn tick, {seen, left} ->
    {part, left} = Enum.split(left, 1)

    {{felling, _}, first} = cpu.(fn -> :timer.tc(fn -> Enum.each(part, fell) end) end)
    {micros, second} = cpu.(step)
    seen = if rem(tick, 100) == 0, do: leaves_left.(), else: seen
    {{felling + micros, seen, first + second}, {seen, left}}
  end)

spent = Enum.map(decaying, &elem(&1, 2))

summary = fn micros ->
  sorted = Enum.sort(micros)
  at = fn p -> Enum.at(sorted, min(length(sorted) - 1, floor(length(sorted) * p))) end
  %{ticks: length(sorted), p50: at.(0.5), p99: at.(0.99), max: List.last(sorted)}
end

result = %{
  quiet_micros: summary.(quiet),
  cpu_ms: %{
    quiet_per_tick: quiet_cpu / 400,
    per_tick: Enum.sum(spent) / ticks,
    slowest: Enum.max(spent),
    total: Enum.sum(spent)
  },
  leaves: standing,
  trees_per_tick: pace,
  drops: drops,
  decaying_micros: summary.(Enum.map(decaying, &elem(&1, 0))),
  worst_hundred:
    decaying
    |> Enum.map(&elem(&1, 0))
    |> Enum.chunk_every(100)
    |> Enum.map(summary)
    |> Enum.max_by(& &1.p50),
  # The slowest ticks, `[micros, tick]`: spread out they are the host's, together the leaves'.
  slowest:
    decaying
    |> Enum.with_index(fn {micros, _, _}, tick -> [micros, tick] end)
    |> Enum.sort(:desc)
    |> Enum.take(12),
  sampled_leaves: decaying |> Enum.map(&elem(&1, 1)) |> Enum.take_every(100),
  load: :os.cmd(~c"uptime") |> to_string() |> String.trim()
}

File.write!(output, JSON.encode!(result))
IO.inspect(result, limit: :infinity)
Application.stop(:valimc)
File.rm_rf!(base)
