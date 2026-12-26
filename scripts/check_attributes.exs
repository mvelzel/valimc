# VMC-053r8: the values of environment attributes against `EnvironmentOracle values`: every one
# that something changes, in the dimension types, biomes and timelines of a random pack, at random
# times of its clocks in random weather.
#
#   mix run --no-start scripts/check_attributes.exs VALUES WORLD
alias Valimc.Data.{AttributeValues, Environment, Facts, Registries, Tags}
alias Valimc.World.Attributes

[values, world] = System.argv()
:ok = Application.ensure_loaded(:valimc)
Tags.publish(Tags.prepare(Valimc.Commands.Datapacks.tags_at_start!(world)))

# Colours as a list, and all floats as Java's.
even = fn
  even, tuple when is_tuple(tuple) -> even.(even, Tuple.to_list(tuple))
  even, list when is_list(list) -> Enum.map(list, &even.(even, &1))
  even, %{} = map -> Map.new(map, fn {key, value} -> {key, even.(even, value)} end)
  _even, number when is_number(number) -> Valimc.Data.Float32.round(number * 1.0)
  _even, other -> other
end

names = Map.keys(Facts.read!("registry/environment.json")["attributes"])
rows = values |> File.read!() |> JSON.decode!()

wrong =
  for %{"type" => type, "clocks" => clocks, "values" => changed} = row <- rows,
      moment = %{clocks: clocks, rain: row["rain"], thunder: row["thunder"]},
      biome = row["biome"] && Registries.id("minecraft:worldgen/biome", row["biome"]),
      name <- names,
      {kind, start} = AttributeValues.start(name),
      vanilla = even.(even, Map.get(changed, name, start)),
      {base, others} = Attributes.everywhere_in(type, name, moment),
      ours = Map.get(Map.new(others), biome, base),
      even.(even, ours) != vanilla or
        ours != Attributes.value_in(type, name, biome, moment),
      do: {name, kind, Map.delete(row, "values"), vanilla, ours}

for {name, kind, row, vanilla, ours} <- Enum.take(wrong, 6) do
  IO.puts("#{name} (#{kind}) #{inspect(row)}")
  IO.puts("  vanilla #{inspect(vanilla)}\n  ours    #{inspect(ours)}")
  IO.puts("  #{inspect(Environment.dimension_type(row["type"])["attributes"][name])}")
end

wrong |> Enum.frequencies_by(&elem(&1, 0)) |> then(&if(&1 != %{}, do: IO.inspect(&1)))
if wrong != [], do: raise("#{length(wrong)} values differ from vanilla's")
Tags.publish(Tags.prepare(Tags.vanilla()))

IO.puts("PASS: #{length(names)} attributes at #{length(rows)} moments")
