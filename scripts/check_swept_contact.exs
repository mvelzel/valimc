alias Valimc.Data.Box
[path] = System.argv()
cases = path |> File.read!() |> :json.decode()

for c <- cases["clips"] do
  actual = Box.clip(List.to_tuple(c["box"]), List.to_tuple(c["from"]), List.to_tuple(c["to"]))

  expected = if c["clip"] == :null, do: nil, else: c["clip"]

  unless if(actual, do: Tuple.to_list(actual)) == expected,
    do: raise("Native segment clip mismatch #{inspect(c)} #{inspect(actual)}")
end

IO.puts("PASS: #{length(cases["clips"])} segment entries.")
