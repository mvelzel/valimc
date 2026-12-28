alias Valimc.Living.Effects
[path] = System.argv()
facts = :json.decode(File.read!(path))

unless facts["version"] == Valimc.Data.Version.minecraft() and
         facts["data_version"] == Valimc.Data.Version.data_version() and
         facts["server_sha1"] == Valimc.Data.Version.server_sha1(),
       do: raise("Wrong native status reference")

decode = fn nodes -> Enum.map(nodes, &List.to_tuple/1) end

for row <- facts["cases"] do
  Enum.reduce(row["operations"], decode.(row["initial"]), fn operation, state ->
    {actual, extra} =
      case operation["op"] do
        "update" ->
          {:ok, next, changed} = Effects.refresh(state, decode.(operation["input"]))
          {next, changed == operation["changed"]}

        "tick" ->
          {next, remains, promotions} =
            Enum.reduce(1..operation["count"], {state, false, 0}, fn _,
                                                                     {current, _, promotions} ->
              {:ok, next, remains, promoted} = Effects.tick_instance(current)
              {next, remains, promotions + if(promoted, do: 1, else: 0)}
            end)

          {next, remains == operation["remains"] and promotions == operation["promotions"]}
      end

    unless extra and actual == decode.(operation["state"]) and Effects.valid_instance?(actual),
      do: raise("Native status transition differs: #{inspect({state, operation, actual})}")

    actual
  end)
end

IO.puts(
  "PASS: #{length(facts["cases"])} native refresh/server-duration traces, notification flags and suppressed promotions; no live effects claimed."
)
