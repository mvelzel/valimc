# VMC-082: overworld, Nether or End generation of 64 chunks by stage on one
# thread, for comparing two builds: `biomes` (chunk biomes alone), `fill`
# (noise, aquifers and ores), `surface` (biomes, fill and the material rule),
# `terrain` (through carvers), `columns` (with the stored image) and `live`
# (the generation scheduler's jobs, structures and decoration included). A call
# takes eight chunks; `raw_us` holds each call's time per chunk, a fresh state
# every pass, and the digest covers every result.
#
#   MIX_ENV=bench mix run --no-start bench/worldgen_stages.exs overworld|nether|end STAGE PASSES [OUTPUT]
alias Valimc.Native

[dimension, stage, passes | rest] = System.argv()
passes = String.to_integer(passes)
source = "minecraft:" <> if(dimension == "end", do: "the_end", else: dimension)

protocol_biomes =
  Enum.map(
    Valimc.Worldgen.biome_names(),
    &Valimc.Protocol.Data.registry_id("minecraft:worldgen/biome", &1)
  )

# The End's outer islands.
x0 = if dimension == "end", do: 100, else: 0
batches = for x <- 0..7, do: for(z <- 0..7, do: {x0 + x, z})

run = fn state, chunks ->
  {:ok, out} =
    case stage do
      "biomes" ->
        {:ok, {_names, biomes}} = Native.worldgen_chunk_biomes(state, source, chunks)
        {:ok, biomes}

      "fill" ->
        Native.worldgen_fill_terrain(state, chunks)

      "surface" ->
        Native.worldgen_build_terrain(state, source, false, chunks)

      "terrain" ->
        Native.worldgen_build_terrain(state, source, true, chunks)

      "columns" ->
        Native.worldgen_columns(state, source, protocol_biomes, chunks)
    end

  out
end

fresh = fn ->
  {:ok, state} = Valimc.Worldgen.new(20_261_020, "minecraft:" <> dimension)
  state
end

# Live generation's own jobs with structures: the terrain of the 10 × 10 chunks
# around the area with beards, from a start table made empty, then the area
# decorated with its structures' pieces and made full. The time of each
# part per chunk of the area is a sample.
live = fn state ->
  inner = List.flatten(batches)
  starts = Native.gen_starts_new()

  timed = fn f ->
    with {micros, value} <- :timer.tc(f, :nanosecond), do: {micros / 64_000, value}
  end

  {terrain, cells} =
    timed.(fn ->
      for x <- (x0 - 1)..(x0 + 8), z <- -1..8, into: %{} do
        {:ok, cell} = Native.gen_terrain(state, source, starts, x, z)
        {{x, z}, cell}
      end
    end)

  {decorated, _} =
    timed.(fn ->
      for {x, z} <- inner do
        around = for dz <- -1..1, dx <- -1..1, do: cells[{x + dx, z + dz}]
        {:ok, _} = Native.gen_decorate(state, source, starts, {x, z}, around)
      end
    end)

  {full, chunks} =
    timed.(fn ->
      for chunk <- inner do
        {:ok, full} = Native.gen_full(state, cells[chunk], protocol_biomes)
        full
      end
    end)

  {[terrain, decorated, full], chunks}
end

state = fresh.()

# A column's proto cell is a resource: left out.
results =
  case stage do
    "live" -> state |> live.() |> elem(1)
    "columns" -> for chunks <- batches, out <- run.(state, chunks), do: Tuple.delete_at(out, 3)
    _ -> Enum.flat_map(batches, &run.(state, &1))
  end

digest = :crypto.hash(:sha256, :erlang.term_to_binary(results, [:deterministic]))

# Live generation keeps its state: a new one looks for the strongholds again.
pass = fn
  "live" ->
    state |> live.() |> elem(0)

  _ ->
    state = fresh.()

    for chunks <- batches do
      started = System.monotonic_time(:nanosecond)
      _ = run.(state, chunks)
      (System.monotonic_time(:nanosecond) - started) / 8000
    end
end

# A pass's calls repeat: each one's least time over the passes.
raw = 1..passes |> Enum.map(fn _ -> pass.(stage) end) |> Enum.zip_with(&Enum.min/1)

{uptime, 0} = System.cmd("uptime", [])

result = %{
  scene: "#{dimension} #{stage}",
  mobs: 64,
  mean_us: Float.round(if(stage == "live", do: Enum.sum(raw), else: Enum.sum(raw) / 8), 1),
  digest: digest |> Base.encode16(case: :lower) |> binary_part(0, 16),
  load: uptime |> String.split("averages: ") |> List.last() |> String.trim()
}

IO.puts(JSON.encode!(result))

with [output | _] <- rest do
  File.write!(output, JSON.encode!(Map.put(result, :raw_us, raw)) <> "\n", [:append])
end
