# VMC-054c: ValiMC reads and writes structure files as vanilla's `StructureTemplate`
# (`StructureFileOracle`): every template of the jar comes out as vanilla saves it again,
# with its blocks and palette in the same order, the generator takes each, and older
# ones are upgraded as vanilla's fixer upgrades them.
#
#   mix run scripts/check_structure_files.exs FILES.json
alias Valimc.Data.NBT
alias Valimc.Storage.DataFix
alias Valimc.Text.Snbt
alias Valimc.Worldgen.StructureFile

Valimc.Protocol.Data.load!()
Valimc.Data.BlockFacts.install!()

[path] = System.argv()

%{"templates" => templates, "full" => full, "upgrades" => upgrades} =
  path |> File.read!() |> JSON.decode!()

tag = fn text ->
  {:ok, tag} = NBT.read_compressed(Base.decode64!(text), :gzip, NBT.disk_limits())
  tag
end

wrong =
  for {bit, state} <- Enum.with_index(String.graphemes(full)),
      StructureFile.full?(state) != (bit == "1"),
      do: {Valimc.Data.Blocks.name(Valimc.Data.Blocks.block_id(state)), state, bit}

if wrong != [],
  do: raise("full blocks differ: #{inspect(Enum.take(wrong, 20))} of #{length(wrong)}")

failures =
  (templates ++ upgrades)
  |> Task.async_stream(
    fn row ->
      ours =
        if String.starts_with?(row["name"], "upgrade") do
          with {:ok, upgraded} <- DataFix.upgrade(:structure, tag.(row["file"])), do: upgraded
        else
          with {:ok, template} <- StructureFile.read(tag.(row["file"])),
               {:ok, _handle} <-
                 Valimc.Native.worldgen_own_template(StructureFile.entry(template)),
               do: StructureFile.write(template)
        end

      theirs = tag.(row["saved"])

      if not match?({:compound, _}, ours) or not NBT.same?(ours, theirs) do
        show = fn tag ->
          if match?({:compound, _}, tag),
            do: String.slice(Snbt.to_string(tag), 0, 1500),
            else: inspect(tag)
        end

        "#{row["name"]}\n  ValiMC  #{show.(ours)}\n  vanilla #{show.(theirs)}"
      end
    end,
    timeout: 60_000,
    ordered: false
  )
  |> Enum.flat_map(fn {:ok, failure} -> List.wrap(failure) end)

if failures != [] do
  failures |> Enum.take(5) |> Enum.each(&IO.puts/1)

  IO.puts(
    "FAIL: #{length(failures)} of #{length(templates) + length(upgrades)} structures differ"
  )

  System.halt(1)
end

IO.puts(
  "PASS: #{length(templates)} templates read and written as vanilla's, #{length(upgrades)} upgraded"
)
