# VMC-054b: dialogs written as data against `DialogOracle cases`.
alias Valimc.Data.NBT
alias Valimc.Text.Dialog

[path] = System.argv()
raw = JSON.decode!(File.read!(path))
true = raw["version"] == Valimc.Data.Version.minecraft()

tag = fn hex ->
  {:ok, tag} = NBT.decode(Base.decode16!(hex, case: :lower), NBT.disk_limits())
  tag
end

for row <- raw["dialogs"] do
  got = Dialog.canonical(tag.(row["tag"]))

  same? =
    case got do
      {:ok, saved} -> row["accepted"] and NBT.same?(tag.(row["saved"]), saved)
      {:error, _} -> not row["accepted"]
    end

  if not same? do
    raise "dialog #{row["snbt"]}\nwant #{inspect(row["saved"] && tag.(row["saved"]), limit: :infinity)}\n" <>
            "got  #{inspect(got, limit: :infinity)}"
  end
end

accepted = Enum.count(raw["dialogs"], & &1["accepted"])
IO.puts("#{length(raw["dialogs"])} dialogs, #{accepted} of them read, as vanilla does")
