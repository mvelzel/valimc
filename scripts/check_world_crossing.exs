# VMC-055c: a world in which vanilla saved every file it keeps outside its
# regions (WorldCrossingOracle) becomes ValiMC's and is exported again, once as
# it is and once without the files the import kept, for the oracle to load both.
alias Valimc.Player.Storage
alias Valimc.Storage.Anvil.{Export, Import}

[facts_path, out_dir] = System.argv()
File.rm_rf!(out_dir)
File.mkdir_p!(out_dir)
Valimc.Protocol.Data.load!()
Valimc.Data.BlockFacts.install!()
facts = facts_path |> File.read!() |> JSON.decode!()
imported = Path.join(out_dir, "imported-world")

{:ok, report} = Import.run(facts["world"], imported)
unless report.error_count == 0, do: raise("import errors: #{inspect(report.errors)}")

unless report.players == length(facts["players"]),
  do: raise("#{report.players} players for #{length(facts["players"])}")

{:ok, stored} = Storage.reduce(imported, [], fn {uuid, _state}, all -> {:ok, [uuid | all]} end)

for player <- facts["players"],
    {:ok, uuid} = Valimc.Data.UUID.parse(player),
    uuid not in stored,
    do: raise("#{player} is not stored")

{:ok, _} = Export.run(imported, Path.join(out_dir, "exported-world"))

bare = Path.join(out_dir, "bare-world")
File.cp_r!(imported, bare)
File.rm_rf!(Path.join(bare, "vanilla"))
{:ok, _} = Export.run(bare, Path.join(out_dir, "exported-bare"))

IO.puts("PASS: #{report.players} players and the world's data imported, and exported twice")
