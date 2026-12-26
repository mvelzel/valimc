# VMC-053o, VMC-060b1: `/locate structure` finds what vanilla's `findNearestMapStructure`
# finds (LocateOracle): per seed, position and target (every structure and
# structure tag), the locate position
# and structure, or nothing.
[cases_path] = System.argv()
%{"structures" => cases, "biomes" => biome_cases} = cases_path |> File.read!() |> JSON.decode!()

{:ok, _} = Application.ensure_all_started(:crypto)

members = fn
  "#" <> tag -> Map.fetch!(Valimc.Data.Tags.vanilla()["minecraft:worldgen/structure"], tag)
  id -> [id]
end

worlds =
  for seed <- cases |> Enum.map(& &1["seed"]) |> Enum.uniq(), into: %{} do
    {:ok, state} = Valimc.Worldgen.new(String.to_integer(seed))
    {seed, state}
  end

# Each case is one long pure call; several run at once.
answers =
  cases
  |> Task.async_stream(
    fn row ->
      [x, y, z] = row["pos"]

      {:ok, ours} =
        Valimc.Native.worldgen_structure_locate(
          worlds[row["seed"]],
          "minecraft:overworld",
          members.(row["target"]),
          {x, y, z},
          100,
          nil
        )

      with {a, b, c, id} <- ours, do: [a, b, c, id]
    end,
    timeout: :infinity
  )
  |> Enum.map(fn {:ok, ours} -> ours end)

failures =
  for {row, ours} <- Enum.zip(cases, answers), ours != row["found"] do
    {row["seed"], row["pos"], row["target"], want: row["found"], got: ours}
  end

found = Enum.count(answers, &(&1 != nil))

# `/locate biome` (VMC-060b1), as the command searches in each dimension.
settings = %{"minecraft:nether" => "minecraft:nether", "minecraft:the_end" => "minecraft:end"}
biome_tags = Valimc.Data.Tags.vanilla()["minecraft:worldgen/biome"]
biome_name = &Valimc.Protocol.Data.registry_name("minecraft:worldgen/biome", &1)

biome_failures =
  biome_cases
  |> Enum.group_by(&{&1["seed"], &1["source"]})
  |> Enum.flat_map(fn {{seed, source}, rows} ->
    noise = Map.get(settings, source, "minecraft:overworld")
    {:ok, state} = Valimc.Worldgen.new(String.to_integer(seed), noise)

    rows
    |> Task.async_stream(
      fn %{"target" => target, "pos" => [x, y, z]} = row ->
        names =
          case target do
            "#" <> tag -> Enum.map(Map.fetch!(biome_tags, tag), biome_name)
            id -> [id]
          end

        {:ok, ours} = Valimc.Native.worldgen_biome_locate(state, source, names, {x, y, z})
        ours = ours && Tuple.to_list(ours)
        if ours != row["found"], do: {source, row["pos"], target, want: row["found"], got: ours}
      end,
      timeout: :infinity
    )
    |> Enum.flat_map(fn {:ok, failure} -> List.wrap(failure) end)
  end)

failures = failures ++ biome_failures

if failures != [] do
  for failure <- Enum.take(failures, 10), do: IO.inspect(failure)

  IO.puts(
    "FAIL: #{length(failures)} of #{length(cases) + length(biome_cases)} locate results differ"
  )

  System.halt(1)
end

IO.puts(
  "PASS: #{length(cases)} structure searches (#{found} found) and #{length(biome_cases)} for biomes equal vanilla's"
)
