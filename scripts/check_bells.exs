# Which hits ring a bell (VillageOracle bells, VMC-044e5): vanilla's
# `BellBlock.isProperHit` for every bell state, face and a set of hit
# heights around its 0.8124F top must equal `Bell.proper_hit?/3`.
alias Valimc.Blocks.Bell

[path] = System.argv()
Valimc.Data.BlockFacts.install!()
%{"hits" => hits} = path |> File.read!() |> JSON.decode!()
unless length(hits) >= 32 * 6 * 10, do: raise("Incomplete bell hits")

for [state, face, y, rings] <- hits do
  unless Bell.proper_hit?(state, face, y) == rings,
    do: raise("bell state #{state} face #{face} at #{y}: vanilla rings #{rings}")
end

IO.puts(
  "PASS: #{length(hits)} bell hits ring as vanilla's isProperHit (attachments, facings, faces and heights)"
)
