# VMC-024: ValiMC's terrain equals vanilla's block for block (TerrainOracle):
# every noise settings entry over three seeds, chunks near the origin and far
# away, filled from the final density and the aquifer (`fill`), then with the
# material rule applied (`surface`, VMC-024b), then carved (`carve`, VMC-024c),
# with the same fluid positions marked for post-processing and, in the last two,
# the same biome in every block. Arguments are
# MODE PATH pairs, checked in order in one run (VMC-076d).
alias Valimc.Data.Blocks

source = fn
  "minecraft:end" -> "minecraft:the_end"
  "minecraft:nether" -> "minecraft:nether"
  _ -> "minecraft:overworld"
end

check = fn mode, path ->
  cases = (path |> File.read!() |> JSON.decode!())["cases"]

  run_length = fn ids ->
    ids
    |> Enum.chunk_by(& &1)
    |> Enum.flat_map(&[hd(&1), length(&1)])
  end

  biomes = List.to_tuple(Valimc.Worldgen.biome_names())

  name = fn id -> Blocks.name(Blocks.block_id(id)) end

  results =
    cases
    |> Enum.group_by(&{&1["seed"], &1["settings"]})
    |> Enum.flat_map(fn {{seed, settings}, rows} ->
      {:ok, state} = Valimc.Worldgen.new(String.to_integer(seed), settings)

      chunks = Enum.map(rows, &{&1["x"], &1["z"]})

      {:ok, filled} =
        case mode do
          "fill" ->
            with {:ok, filled} <- Valimc.Native.worldgen_fill_terrain(state, chunks),
                 do: {:ok, for({blocks, updates} <- filled, do: {blocks, updates, []})}

          "surface" ->
            Valimc.Native.worldgen_build_terrain(state, source.(settings), false, chunks)

          "carve" ->
            Valimc.Native.worldgen_build_terrain(state, source.(settings), true, chunks)
        end

      Enum.zip(rows, filled)
    end)

  for {row, {blocks, updates, runs}} <- results do
    where = "#{row["settings"]} seed #{row["seed"]} chunk #{row["x"]},#{row["z"]}"
    ids = for <<id::16 <- blocks>>, do: id

    if run_length.(ids) != row["runs"] do
      expected =
        row["runs"]
        |> Enum.chunk_every(2)
        |> Enum.flat_map(fn [id, n] -> List.duplicate(id, n) end)

      index = Enum.zip(ids, expected) |> Enum.find_index(fn {a, b} -> a != b end)
      height = div(length(expected), 256)
      {y, x, z} = {rem(index, height), rem(div(index, height), 16), div(index, height * 16)}

      raise "#{where}: block #{index} (local x #{x}, z #{z}, y index #{y}) is " <>
              "#{name.(Enum.at(ids, index))}, vanilla has #{name.(Enum.at(expected, index))}"
    end

    ours =
      updates |> Enum.map(fn {x, y, z} -> "#{x},#{y},#{z}" end) |> Enum.sort() |> Enum.dedup()

    unless ours == Enum.sort(row["fluid_updates"]),
      do:
        raise(
          "#{where}: fluid updates differ: #{length(ours)} vs vanilla's #{length(row["fluid_updates"])}"
        )

    # The biomes go up to the dimension's top, vanilla's here to the noise's.
    vanilla = row |> Map.get("biomes", []) |> Enum.chunk_every(2)

    {ours, _} =
      Enum.flat_map_reduce(runs, vanilla |> Enum.map(&List.last/1) |> Enum.sum(), fn
        _, 0 -> {[], 0}
        {biome, n}, left -> {[[elem(biomes, biome), min(n, left)]], left - min(n, left)}
      end)

    unless ours == vanilla, do: raise("#{where}: the blocks' biomes differ")
  end

  blocks =
    Enum.sum(
      for {row, _} <- results, do: row["runs"] |> Enum.drop(1) |> Enum.take_every(2) |> Enum.sum()
    )

  updates = Enum.sum(for {row, _} <- results, do: length(row["fluid_updates"]))

  IO.puts(
    "PASS: #{length(results)} #{%{"fill" => "noise-filled", "surface" => "surfaced", "carve" => "carved"}[mode]} chunks " <>
      "(#{blocks} blocks, #{updates} fluid updates) " <>
      "equal vanilla's block for block"
  )
end

for [mode, path] <- Enum.chunk_every(System.argv(), 2), do: check.(mode, path)
