# Hives (VMC-043j2, HiveOracle): which blocks a campfire's smoke passes on its
# way to a hive, into which its bees come out and which fire drives them out,
# for every state, and the smoke through random columns, against vanilla's.
alias Valimc.Blocks.Beehive
alias Valimc.World.Section.Hives

[path] = System.argv()
data = path |> File.read!() |> :json.decode()
{x, y, z} = hive = {8, 70, 8}
[_ | _] = columns = data["columns"]
lit = Valimc.Data.Blocks.state("campfire", %{"lit" => "true"})
soul = Valimc.Data.Blocks.state("soul_campfire", %{"lit" => "true"})

same = fn got, want, what ->
  if got != want, do: raise("#{what}: #{inspect(got)}, vanilla #{inspect(want)}")
end

# The cell below the hive first.
smoke = fn column ->
  below = Map.new(Enum.with_index(column, 1), fn {state, down} -> {{x, y - down, z}, state} end)
  Beehive.smokey?(hive, &Map.get(below, &1, 0))
end

states = byte_size(data["high"])
if states < 30_000, do: raise("Incomplete hives")
# The oracle knows its campfires.
if Enum.all?(columns, &(List.last(&1) == 0)), do: raise("No smoke")
at = fn key, state -> :binary.at(data[key], state) == ?1 end

for state <- 0..(states - 1) do
  same.(smoke.([state, 0, lit]), at.("high", state), "Smoke under #{state}")
  same.(smoke.([0, state, soul]), at.("low", state), "Smoke past #{state} on its fire")
  same.(Beehive.open?(state, {x, y, z - 1}), at.("front", state), "A bee out into #{state}")
  same.(Hives.fire?(state), at.("fire", state), "Fire #{state}")
end

for row <- columns do
  {column, [smoky]} = Enum.split(row, 7)
  same.(smoke.(column), smoky == 1, "Smoke through #{inspect(column)}")
end

IO.puts("hives: #{states} states and #{length(columns)} columns of smoke match")
