# VMC-032c4: a weathering copper chest's random tick against `CopperOracle cases`:
# the same draws taken and the same state written, among copper neighbours.
[path] = System.argv()
raw = JSON.decode!(File.read!(path))
true = raw["version"] == Valimc.Data.Version.minecraft() and length(raw["cases"]) == 4000

for row <- raw["cases"] do
  state = row["state"]
  cells = Map.new(row["neighbours"], fn [x, y, z, block] -> {{x, y, z}, block} end)
  read = fn {x, y, z} -> Map.get(cells, {x, y - 64, z}, 0) end
  {:ok, draws} = Agent.start_link(fn -> {row["draws"], 0} end)

  random = fn 16_777_216 ->
    Agent.get_and_update(draws, fn {[d | rest], n} -> {d, {rest, n + 1}} end)
  end

  context = %{viewed?: fn {0, 64, 0} -> row["open"] end}
  effects = Valimc.Blocks.CopperChest.random_tick({0, 64, 0}, state, read, random, context)
  {left, used} = Agent.get(draws, & &1)
  Agent.stop(draws)

  expected = if row["set"], do: [{:set, {0, 64, 0}, row["set"]}], else: []

  unless effects == expected and used == length(row["draws"]) and left == [],
    do: raise("copper chest tick mismatch: #{inspect(row)}: #{inspect({effects, used})}")
end

changed = Enum.count(raw["cases"], & &1["set"])
IO.puts("PASS: 4000 native copper chest random ticks (#{changed} weathered), draws and writes")
