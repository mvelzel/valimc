alias Valimc.Entity.ExperienceOrbs
[path] = System.argv()
data = path |> File.read!() |> :json.decode()

unless length(data["merges"]) == 600 and length(data["awards"]) == 144,
  do: raise("Incomplete native orb merges or awards")

for {row, index} <- Enum.with_index(data["merges"]) do
  before = row["before"]

  orbs =
    Map.new(before, fn o ->
      {o["id"],
       %{value: o["value"], count: o["count"], age: o["age"], at: List.to_tuple(o["position"])}}
    end)

  {merged, absorbed} = ExperienceOrbs.merge(orbs, Enum.map(before, & &1["id"]))

  for {o, a} <- Enum.zip(before, row["after"]) do
    actual =
      if o["id"] in absorbed,
        do: %{"removed" => true},
        else: %{
          "removed" => false,
          "count" => merged[o["id"]].count,
          "age" => merged[o["id"]].age
        }

    expected = if a["removed"], do: %{"removed" => true}, else: a

    unless actual == expected,
      do: raise("Orb merge mismatch #{index}: #{inspect(row)}\n#{inspect({merged, absorbed})}")
  end
end

for {row, index} <- Enum.with_index(data["awards"]) do
  {:ok, picks} = Agent.start_link(fn -> row["picks"] end)
  pick = fn -> Agent.get_and_update(picks, fn [p | rest] -> {p, rest} end) end
  actual = ExperienceOrbs.plan(row["amounts"], pick, row["base"])
  [] = Agent.get(picks, & &1)
  Agent.stop(picks)
  expected = Enum.map(row["orbs"], fn [_id, value, count] -> {value, count} end)

  unless actual == expected and
           Enum.map(row["orbs"], &hd/1) ==
             Enum.to_list(row["base"]..(row["base"] + length(expected) - 1)//1),
         do: raise("Orb award mismatch #{index}: #{inspect(row)}\n#{inspect(actual)}")
end

IO.puts(
  "PASS: #{length(data["merges"])} merge scenes and #{length(data["awards"])} award spawn plans"
)
