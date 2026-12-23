# Game events in a busy section (VMC-051e): 200 cows with their minds on one
# flat section (128 x 128 blocks), 64 clocks of two observers that open and
# shut a trapdoor each, stepped tick by tick. With `none` nothing listens; with
# `far` one sensor does, in a corner; with `full` 1,024 sensors and 64 shriekers
# stand between them, every four blocks. `none` also runs on a tree from before
# game events, which it is compared with. `cpu_ms` is the processor time of the
# whole VM, and `reductions` the work of the section's process as the VM counts
# it, which a busy host does not change.
#   MIX_ENV=bench python3 scripts/heavy.py mix run --no-start bench/vibrations.exs OUT.json none|far|full [TICKS]
alias Valimc.Data.{Blocks, Grid}
alias Valimc.Entity.{Body, Store}
alias Valimc.World
alias Valimc.World.Region

[output, mode | rest] = System.argv()
ticks = String.to_integer(Enum.at(rest, 0, "1000"))
base = Path.join(System.tmp_dir!(), "valimc-vibrations-#{System.unique_integer([:positive])}")

for {key, value} <- [
      world_path: base,
      port: 0,
      generator: :flat,
      region_ticks: :manual,
      console: false
    ],
    do: Application.put_env(:valimc, key, value)

{:ok, _} = Application.ensure_all_started(:valimc)
:rand.seed(:exsss, {51, 0, 5})
World.GameRules.set(:spawn_mobs, false)

key = {500, 500}
{:ok, owner} = World.owner(Grid.section(:overworld, key, :section))
:ok = Region.ticket(owner, key, :forced, World.RegionGeneration.chunks_of(key))
{x0, z0} = {500 * 128, 500 * 128}

# A busy host may not answer an edit in time; it is then asked again.
set = fn edits, set ->
  with {:ok, observed} <- Region.observe_blocks(owner, Map.keys(edits)),
       {:ok, _} <- Region.set_blocks(owner, observed.fence, edits) do
    :ok
  else
    {:error, {:retry, _}} -> set.(edits, set)
  end
end

place = fn cells ->
  for part <- Enum.chunk_every(cells, 100), do: set.(Map.new(part), set)
end

if mode == "full" do
  sensor = Blocks.default_state("sculk_sensor")
  place.(for x <- 1..125//4, z <- 1..125//4, do: {{x0 + x, 64, z0 + z}, sensor})
  shrieker = Blocks.default_state("sculk_shrieker")
  place.(for x <- 3..115//16, z <- 3..115//16, do: {{x0 + x, 64, z0 + z}, shrieker})
end

if mode == "far", do: place.([{{x0 + 1, 64, z0 + 1}, Blocks.default_state("sculk_sensor")}])

for x <- 8..120//16, z <- 8..120//16 do
  at = {x0 + x, 64, z0 + z}
  {bx, by, bz} = at
  trapdoor = Blocks.state("oak_trapdoor", %{"half" => "bottom", "facing" => "north"})
  place.([{{bx - 1, by, bz}, trapdoor}])
  place.([{at, Blocks.state("observer", %{"facing" => "east"})}])
  place.([{{bx + 1, by, bz}, Blocks.state("observer", %{"facing" => "west"})}])
  place.([{{bx + 2, by, bz}, trapdoor}])
end

spot = fn -> {x0 + 4 + :rand.uniform(118) + 0.5, 64.0, z0 + 4 + :rand.uniform(118) + 0.5} end

cows =
  for _ <- 1..200 do
    {:ok, body} = Body.new("minecraft:cow")
    Store.body_record(body, :crypto.strong_rand_bytes(16), spot.())
  end

for part <- Enum.chunk_every(cows, 50), do: :ok = Region.drop_items(owner, part)

step = fn ->
  {micros, {:ok, _}} = :timer.tc(fn -> Region.step(owner, 1) end)
  micros
end

cpu = fn -> elem(:erlang.statistics(:runtime), 0) end
for _ <- 1..300, do: step.()
work = fn -> elem(Process.info(elem(owner, 0), :reductions), 1) end
before = cpu.()
worked = work.()
samples = for _ <- 1..ticks, do: step.()
spent = cpu.() - before
worked = work.() - worked

# How many events a tick raises, and what one costs that nobody hears.
{raised, unheard} =
  if mode != "none" or Code.ensure_loaded?(World.GameEvents) do
    calls = [{World.GameEvents, :emit, 4}, {World.GameEvents, :emit_at, 4}]
    for call <- calls, do: :erlang.trace_pattern(call, true, [:call_count])
    :erlang.trace(elem(owner, 0), true, [:call])
    for _ <- 1..200, do: step.()

    counts =
      for call <- calls, {:call_count, n} = :erlang.trace_info(call, :call_count), do: n

    for call <- calls, do: :erlang.trace_pattern(call, false, [:call_count])
    :erlang.trace(elem(owner, 0), false, [:call])

    parent = self()

    :sys.replace_state(
      elem(owner, 0),
      fn state ->
        at = {x0 + 64.5, 200.0, z0 + 64.5}
        emit = fn _ -> apply(World.GameEvents, :emit, [:step, at, nil, 1]) end
        {micros, _} = :timer.tc(fn -> Enum.each(1..1_000_000, emit) end)
        send(parent, {:unheard, micros / 1000})
        state
      end,
      60_000
    )

    nanos =
      receive do
        {:unheard, nanos} -> nanos
      end

    {Enum.sum(counts) / 200, nanos}
  else
    {nil, nil}
  end

sorted = Enum.sort(samples)
at = fn p -> Enum.at(sorted, min(length(sorted) - 1, floor(length(sorted) * p))) end

result = %{
  mode: mode,
  load: String.trim(elem(System.cmd("uptime", []), 0)),
  ticks: ticks,
  micros: %{p50: at.(0.5), p99: at.(0.99), max: List.last(sorted)},
  cpu_ms_per_tick: spent / ticks,
  reductions_per_tick: div(worked, ticks),
  events_per_tick: raised,
  unheard_nanos: unheard
}

IO.inspect(result)
File.write!(output, JSON.encode!(%{result: result, samples: samples}))
Application.stop(:valimc)
File.rm_rf!(base)
