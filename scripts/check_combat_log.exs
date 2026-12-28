# VMC-097i: `Valimc.Living.CombatLog`'s death messages against vanilla's own
# `CombatTracker` (`CombatLogOracle`).
alias Valimc.Living.CombatLog
alias Valimc.Protocol.ItemStack

[path] = System.argv()
raw = path |> File.read!() |> JSON.decode!()
true = raw["version"] == Valimc.Data.Version.minecraft()

named = %{
  ItemStack.new("iron_sword")
  | components: %{"minecraft:custom_name" => {:string, "Fang"}}
}

weapon = &elem({nil, ItemStack.new("iron_sword"), named}, &1)

shape = fn message ->
  {:compound, %{"translate" => {:string, key}, "with" => with}} =
    if is_struct(message), do: message.tag, else: message

  names =
    case with do
      {:list, {:string, names}} -> names
      {:list, {:compound, list}} -> list
    end

  names =
    for name <- names do
      case name do
        name when is_binary(name) -> name
        # A mixed list wraps its strings.
        %{"" => {:string, name}} -> name
        _ -> "[item]"
      end
    end

  {key, names}
end

count =
  for scene <- raw["scenes"], reduce: 0 do
    count ->
      Enum.reduce(scene, %CombatLog{}, fn row, log ->
        place =
          cond do
            row["block"] >= 0 -> CombatLog.place(row["block"])
            row["wet"] -> :water
            true -> nil
          end

        by =
          row["by"] &&
            %{
              name: {:string, row["by"]},
              weapon: weapon.(row["weapon"]),
              living: row["living"],
              player: false
            }

        entry = %{
          source: String.to_existing_atom(row["type"]),
          damage: row["damage"],
          fall: row["fall"] * 1.0,
          place: place,
          by: by
        }

        log = CombatLog.record(log, row["tick"], true, entry)
        credit = if row["credit"] != "", do: {:string, row["credit"]}
        got = log |> CombatLog.message({:string, "Victim"}, credit) |> shape.()

        if got != {row["key"], row["with"]},
          do:
            raise("#{inspect(got)} for #{inspect(scene)}: #{row["key"]} #{inspect(row["with"])}")

        if row["died"], do: CombatLog.recheck(log, row["tick"], false), else: log
      end)

      count + length(scene)
  end

IO.puts("PASS: #{count} death messages equal vanilla's")
