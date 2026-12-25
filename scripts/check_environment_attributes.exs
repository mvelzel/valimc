# VMC-060b2: every environment attribute has vanilla's value, to the bit, in each
# dimension over the clock, the biomes and the weather (`EnvironmentAttributeOracle`).
#
#   mix run scripts/check_environment_attributes.exs CASES.json
alias Valimc.Data.EnvironmentAttributes

[path] = System.argv()
%{"rows" => rows} = path |> File.read!() |> JSON.decode!()

float = fn bits ->
  <<value::float-32>> = <<bits::32>>
  value
end

failures =
  rows
  |> Task.async_stream(fn row ->
    weather = {float.(row["rain"]), float.(row["thunder"])}

    for {name, wanted} <- row["values"] do
      %{"type" => type} = EnvironmentAttributes.fetch(name)

      wanted =
        cond do
          EnvironmentAttributes.number?(name) -> float.(wanted)
          type in ~w(rgb_color argb_color) -> wanted |> Enum.map(float) |> List.to_tuple()
          true -> EnvironmentAttributes.written(type, wanted)
        end

      got =
        EnvironmentAttributes.value(name, row["dimension"], row["biome"], row["time"], weather)

      if got != wanted, do: {name, Map.delete(row, "values"), want: wanted, got: got}
    end
  end)
  |> Enum.flat_map(fn {:ok, answers} -> Enum.reject(answers, &is_nil/1) end)

if failures != [] do
  failures |> Enum.uniq_by(&elem(&1, 0)) |> Enum.take(12) |> Enum.each(&IO.inspect/1)
  IO.puts("FAIL: #{length(failures)} values differ")
  System.halt(1)
end

IO.puts(
  "PASS: #{Enum.sum_by(rows, &map_size(&1["values"]))} values of environment attributes equal vanilla's"
)
