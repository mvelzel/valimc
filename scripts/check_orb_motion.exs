alias Valimc.Entity.OrbMotion
[path] = System.argv()
data = path |> File.read!() |> JSON.decode!()
true = data["version"] == Valimc.Data.Version.minecraft()
true = data["server_sha1"] == Valimc.Data.Version.server_sha1()
true = length(data["launches"]) == 56

bits = fn vector ->
  for n <- Tuple.to_list(vector),
      do: Base.encode16(<<n::float-64>>, case: :lower)
end

tuple = &List.to_tuple/1

Enum.each(data["launches"], fn row ->
  {:ok, result} =
    OrbMotion.launch(tuple.(row["position"]), tuple.(row["direction"]), tuple.(row["draws"]))

  unless bits.(result.position) == row["position_bits"] and
           bits.(result.velocity) == row["velocity_bits"],
         do: raise("Native launch differs: #{inspect({row, result})}")
end)

IO.puts("PASS: 56 bit-exact native XP launches (ticks are the orbs stage's).")
