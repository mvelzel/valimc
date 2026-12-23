# A burning forest (VMC-031c): one flat section (128 x 128 blocks) of oaks five
# blocks apart, lit in 64 places, stepped tick by tick until the fire is out or
# TICKS have run. Per tick: the time of the whole region tick and the cells on
# fire. The same ticks before it is lit are the baseline.
#   MIX_ENV=bench python3 scripts/heavy.py mix run --no-start bench/burning_forest.exs OUT.json [TICKS]
alias Valimc.Data.{Blocks, Grid}
alias Valimc.World
alias Valimc.World.Region

[output | rest] = System.argv()
ticks = String.to_integer(Enum.at(rest, 0, "3000"))
base = Path.join(System.tmp_dir!(), "valimc-burning-forest-#{System.unique_integer([:positive])}")

for {key, value} <- [
      world_path: base,
      port: 0,
      generator: :flat,
      region_ticks: :manual,
      console: false
    ],
    do: Application.put_env(:valimc, key, value)

{:ok, _} = Application.ensure_all_started(:valimc)
:persistent_term.put({World.GameRules, :fire_spread_radius_around_player}, -1)
:rand.seed(:exsss, {31, 0, 3})

key = {500, 500}
{:ok, owner} = World.owner(Grid.section(:overworld, key, :section))
chunks = World.RegionGeneration.chunks_of(key)
:ok = Region.ticket(owner, key, :forced, chunks)

{x0, z0} = {500 * 128, 500 * 128}
log = Blocks.default_state("oak_log")
leaves = Blocks.default_state("oak_leaves")

tree = fn x, z ->
  crown =
    for {y, r} <- [{67, 2}, {68, 2}, {69, 1}, {70, 1}], dx <- -r..r, dz <- -r..r, into: %{} do
      {{x + dx, y, z + dz}, leaves}
    end

  Map.merge(crown, Map.new(64..69, &{{x, &1, z}, log}))
end

trunks = for x <- 3..123//5, z <- 3..123//5, do: {x0 + x, z0 + z}

set = fn edits ->
  {:ok, observed} = Region.observe_blocks(owner, Map.keys(edits))
  {:ok, _} = Region.set_blocks(owner, observed.fence, edits)
end

for {x, z} <- trunks, do: set.(tree.(x, z))

step = fn ->
  {micros, {:ok, _}} = :timer.tc(fn -> Region.step(owner, 1) end)
  micros
end

cells = for {x, z} <- trunks, y <- 64..69, do: {x + 1, y, z}

fires = fn ->
  cells
  |> Enum.chunk_every(128)
  |> Enum.map(fn part ->
    {:ok, %{blocks: blocks}} = Region.observe_blocks(owner, part)
    Enum.count(blocks, fn {_, state} -> Blocks.name(Blocks.block_id(state)) == "fire" end)
  end)
  |> Enum.sum()
end

for _ <- 1..200, do: step.()
quiet = for _ <- 1..400, do: step.()

for {x, z} <- Enum.take_random(trunks, 64),
    do: {:ok, 1} = Region.bucket(owner, {:ignite, {x + 1, 64, z}})

{burning, _} =
  Enum.map_reduce(1..ticks, 0, fn tick, seen ->
    micros = step.()
    seen = if rem(tick, 100) == 0, do: fires.(), else: seen
    {{micros, seen}, seen}
  end)

summary = fn micros ->
  sorted = Enum.sort(micros)
  at = fn p -> Enum.at(sorted, min(length(sorted) - 1, floor(length(sorted) * p))) end
  %{ticks: length(sorted), p50: at.(0.5), p99: at.(0.99), max: List.last(sorted)}
end

result = %{
  quiet_micros: summary.(quiet),
  burning_micros: summary.(Enum.map(burning, &elem(&1, 0))),
  worst_hundred:
    burning
    |> Enum.map(&elem(&1, 0))
    |> Enum.chunk_every(100)
    |> Enum.map(summary)
    |> Enum.max_by(& &1.p50),
  # The slowest ticks, `[micros, tick]`: spread out they are the host's, together the fire's.
  slowest:
    burning
    |> Enum.with_index(fn {micros, _}, tick -> [micros, tick] end)
    |> Enum.sort(:desc)
    |> Enum.take(12),
  sampled_fires: burning |> Enum.map(&elem(&1, 1)) |> Enum.take_every(100),
  load: :os.cmd(~c"uptime") |> to_string() |> String.trim()
}

File.write!(output, JSON.encode!(result))
IO.inspect(result, limit: :infinity)
File.rm_rf!(base)
