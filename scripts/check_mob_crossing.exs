# VMC-055b: a world in which vanilla saved every living family
# (MobCrossingOracle) becomes ValiMC's, its families live, and is exported
# again for the oracle to load.
alias Valimc.Entity.{Body, EntityTag, Tags}
alias Valimc.Storage.Anvil.{Export, Import}
alias Valimc.World.{Dimension, RegionStorage}

[facts_path, out_dir] = System.argv()
File.rm_rf!(out_dir)
File.mkdir_p!(out_dir)
Valimc.Protocol.Data.load!()
Valimc.Data.BlockFacts.install!()
facts = facts_path |> File.read!() |> JSON.decode!()
imported = Path.join(out_dir, "imported-world")

{:ok, report} = Import.run(facts["world"], imported)
unless report.error_count == 0, do: raise("import errors: #{inspect(report.errors)}")

# A tree is live when each of it runs; a boat and a minecart do.
runs? = fn type -> Body.runs?(type) or Valimc.Entity.Vehicle.vehicle?(type) end

expected =
  for %{"dimension" => dimension, "types" => types} <- facts["entities"],
      types = String.split(types),
      Enum.all?(types, runs?),
      type <- types,
      do: {dimension, type}

records =
  for dimension <- Dimension.ids(),
      {:ok, keys} = RegionStorage.keys(imported, dimension),
      key <- keys,
      {:ok, stored} = RegionStorage.read(imported, dimension, key),
      record <- stored.items,
      do: {"#{dimension}", record}

live = for {dimension, record} <- records, do: {dimension, record.type}

unless Enum.sort(live) == Enum.sort(expected),
  do: raise("not live: #{inspect(expected -- live)}; not expected: #{inspect(live -- expected)}")

# What ValiMC models is in its fields, not in the text kept beside them, but for
# what a mob that picks up all the same was told about that.
for {_, %{type: type} = record} <- records,
    {name, tag} <- Tags.fields(record[:preserved]),
    name in EntityTag.keys(type),
    {name, EntityTag.taker?(type)} != {"CanPickUpLoot", true},
    do: raise("#{type}: #{name} is kept as text: #{inspect(tag)}")

{:ok, exported} = Export.run(imported, Path.join(out_dir, "exported-world"))

IO.puts(
  "PASS: #{length(live)} of vanilla's entities live, #{report.contents[:entities_preserved]} kept; " <>
    "exported #{exported.chunks} chunks and #{exported.entities} entities"
)
