# VMC-088: a chunk packet's encoding (`Native.encode_chunk`: sections and
# heightmaps, before compression) over generated chunks: the 64 of one
# 8 × 8 area at seed 20261020, decorated and with structures, in one region,
# each encoded PASSES times on one scheduler. `raw_us` holds a pass's time per chunk; the
# digest covers every packet's bytes, so two builds' packets compare.
#
#   MIX_ENV=bench mix run --no-start bench/chunk_packets.exs overworld|nether|end PASSES [OUTPUT]
alias Valimc.Native
alias Valimc.Protocol.Data

[dimension, passes | rest] = System.argv()
passes = String.to_integer(passes)
name = %{"overworld" => "overworld", "nether" => "nether", "end" => "end"}[dimension]
source = %{"overworld" => "overworld", "nether" => "nether", "end" => "the_end"}[dimension]
# The dimension's stored sections (`Valimc.World.Dimension`).
window = %{"overworld" => {0, 24}, "nether" => {4, 16}, "end" => {4, 16}}[dimension]
Valimc.Data.BlockFacts.install!()

biomes =
  Enum.map(Valimc.Worldgen.biome_names(), &Data.registry_id("minecraft:worldgen/biome", &1))

{:ok, state} = Valimc.Worldgen.new(20_261_020, "minecraft:" <> name)
chunks = for x <- 0..7, z <- 0..7, do: {x, z}
starts = Native.gen_starts_new()

cells =
  for x <- -1..8, z <- -1..8, into: %{} do
    {:ok, cell} = Native.gen_terrain(state, "minecraft:" <> source, starts, x, z)
    {{x, z}, cell}
  end

for {x, z} <- chunks do
  around = for dz <- -1..1, dx <- -1..1, do: cells[{x + dx, z + dz}]
  {:ok, _} = Native.gen_decorate(state, "minecraft:" <> source, starts, {x, z}, around)
end

{:ok, region} = Native.region_new(0, 0, 8, :binary.copy(<<0::16>>, 384), 1_073_741_824)
:ok = Native.light_init(region, [])

for {x, z} = chunk <- chunks do
  {:ok, full} = Native.gen_full(state, cells[chunk], biomes)
  :ok = Native.put_column_image(region, x, z, full.image)
end

bits = 15
biome_bits = 7
encode = fn {x, z} -> Native.encode_chunk(region, x, z, 0, bits, biome_bits, window) end
packets = Enum.map(chunks, encode)
true = Enum.all?(packets, &match?({:ok, _}, &1))
digest = :crypto.hash(:sha256, :erlang.term_to_binary(packets, [:deterministic]))

samples =
  for _ <- 1..passes do
    started = System.monotonic_time(:nanosecond)
    Enum.each(chunks, encode)
    (System.monotonic_time(:nanosecond) - started) / 1000 / length(chunks)
  end

sorted = Enum.sort(samples)
{uptime, 0} = System.cmd("uptime", [])

result = %{
  scene: "packets " <> dimension,
  mobs: length(chunks),
  mean_us: Float.round(Enum.sum(samples) / passes, 2),
  p50_us: Float.round(Enum.at(sorted, div(passes, 2)), 2),
  digest: digest |> Base.encode16(case: :lower) |> binary_part(0, 16),
  load: uptime |> String.split("averages: ") |> List.last() |> String.trim()
}

IO.puts(JSON.encode!(result))

with [output | _] <- rest do
  File.write!(output, JSON.encode!(Map.put(result, :raw_us, samples)) <> "\n", [:append])
end
