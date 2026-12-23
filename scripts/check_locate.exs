# VMC-053o: `/locate structure` finds what vanilla's `findNearestMapStructure`
# finds (LocateOracle): per seed, position and target (every structure and
# structure tag, tags through ValiMC's own command facts), the locate position
# and structure, or nothing.
[cases_path] = System.argv()
cases = cases_path |> File.read!() |> JSON.decode!()

{:ok, _} = Application.ensure_all_started(:crypto)

facts =
  Application.app_dir(:valimc, "priv/commands/facts.json") |> File.read!() |> JSON.decode!()

members = fn
  "#" <> tag -> Map.fetch!(facts["structure_tags"], tag)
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

if failures != [] do
  for failure <- Enum.take(failures, 10), do: IO.inspect(failure)
  IO.puts("FAIL: #{length(failures)} of #{length(cases)} locate results differ")
  System.halt(1)
end

IO.puts("PASS: #{length(cases)} locate results equal vanilla's (#{found} found)")
