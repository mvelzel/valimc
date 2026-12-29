# `server.properties`, the server list and the query protocol (VMC-010h) against
# vanilla (`ServerSettingsOracle`).
alias Valimc.Admin.Properties
alias Valimc.Net.{Query, Status, Welcome}
alias Valimc.Protocol.Wire

[path] = System.argv()
oracle = path |> File.read!() |> :json.decode()
hex = &Base.decode16!(&1, case: :lower)

same = fn actual, expected, about ->
  if actual != expected,
    do: raise("#{inspect(about)}: #{inspect(actual)}, vanilla #{inspect(expected)}")
end

# Vanilla writes what it understood back as text; a value it does not is the default.
[%{"values" => defaults} | _] = oracle["files"]
text = fn value -> if value == nil, do: "", else: to_string(value) end

values =
  for %{"bytes" => bytes, "raw" => raw, "values" => vanilla} = file <- oracle["files"],
      reduce: 0 do
    count ->
      read = Properties.parse(hex.(bytes))
      same.(read, raw, bytes)

      checked =
        for {property, _key, type, _variable} <- Properties.settings(), read[property] != nil do
          given = read[property]
          about = {property, given}

          case {type, Properties.value(type, given)} do
            {:seed, {:ok, seed}} ->
              same.(text.(seed), Map.get(file, "seed", ""), about)

            {:threshold, {:ok, nil}} ->
              true = String.to_integer(vanilla[property]) < 0

            # An address as given, and JSON that vanilla reads leniently.
            {type, _} when type in [:address, :json] ->
              :ok

            {:names, {:ok, names}} ->
              {:ok, vanilla} = Properties.value(:names, vanilla[property])
              same.(names, vanilla, about)

            {{:clamp, low, high}, {:ok, value}} ->
              same.(
                value,
                vanilla[property] |> String.to_integer() |> max(low) |> min(high),
                about
              )

            {_, :error} ->
              same.(vanilla[property], defaults[property], about)

            {_, {:ok, value}} ->
              same.(text.(value), vanilla[property], about)
          end
        end

      count + length(checked)
  end

for row <- oracle["status"] do
  sample = for p <- row["players"], do: {hex.(p["uuid"]), p["name"], p["listed"]}

  facts = %{
    motd: row["motd"],
    max: row["max"],
    online: row["online"],
    sample: sample,
    icon: row["icon"] && hex.(row["icon"]),
    signed: row["signed"],
    contact: row["contact"]
  }

  # Vanilla leaves out what a client takes for granted.
  vanilla =
    row["status"]
    |> Map.put_new("enforcesSecureChat", false)
    |> put_in(["players", "sample"], Map.get(row["status"]["players"], "sample", []))

  same.(:json.decode(Status.encode(facts, Valimc.version())), vanilla, row)
end

for row <- oracle["legacy"] do
  facts = %{motd: row["motd"], online: row["online"], max: row["max"]}

  case Status.legacy(hex.(row["packet"]), fn -> facts end) do
    {:ok, reply, host} -> same.({reply, host}, {hex.(row["reply"] || ""), row["host"]}, row)
    :no -> same.(nil, row["reply"], row)
  end
end

for row <- oracle["addresses"] do
  Application.put_env(:valimc, :allowed_connection_ids, row["ids"])
  same.(Valimc.Net.Address.accepted?(row["host"]), row["accepted"], row)
end

Application.put_env(:valimc, :allowed_connection_ids, "")

Enum.reduce(oracle["query"]["steps"], {Query.new(), 1_000_000}, fn step, {state, now} ->
  facts = fn ->
    %{
      name: "§6Gold é",
      version: Valimc.version(),
      world: "world",
      players: step["players"],
      max: 300,
      port: 25_577,
      ip: "127.0.0.1"
    }
  end

  now = if step["later"], do: now + 5_000, else: now
  state = %{state | pruned: now}
  packet = hex.(step["packet"])

  {reply, state} =
    Query.answer(state, step["who"], packet, now, facts, fn -> step["challenge"] end)

  reply = reply && Base.encode16(IO.iodata_to_binary(reply), case: :lower)
  same.(reply, step["reply"], step)
  {state, now}
end)

# What a client is offered before it plays (VMC-054a).
Logger.configure(level: :none)
keys = Map.new(Properties.settings(), fn {property, key, type, _} -> {property, {key, type}} end)

offered = &if(&1 != :null, do: hex.(&1))

# The prompt's fields have no order that counts, and a text alone is one with only that.
prompt = fn bytes ->
  case Valimc.Data.NBT.decode(bytes) do
    {:ok, {:string, _} = text} -> {:compound, %{"text" => text}}
    {:ok, component} -> component
  end
end

pack = fn
  nil ->
    nil

  <<id::binary-size(16), rest::binary>> ->
    {url, rest} = Wire.take_string(rest)
    {hash, <<required, asks, text::binary>>} = Wire.take_string(rest)
    {id, url, hash, required, if(asks == 1, do: prompt.(text), else: text)}
end

for row <- oracle["welcome"] do
  for {_, {key, :text}} <- keys, key != :rcon_password, do: Application.put_env(:valimc, key, "")

  for {property, text} <- row["settings"] do
    {key, type} = keys[property]
    {:ok, value} = Properties.value(type, text)
    Application.put_env(:valimc, key, value)
  end

  bytes = fn packet -> packet && IO.iodata_to_binary(elem(packet, 1)) end
  asked = Welcome.read()
  same.(pack.(bytes.(asked.pack)), pack.(offered.(row["pack"])), row)
  same.(bytes.(asked.links), offered.(row["links"]), row)
end

for row <- oracle["conduct"], do: same.(Welcome.plain(row["file"]), row["text"], row)

IO.puts(
  "#{length(oracle["files"])} files with #{values} settings, #{length(oracle["status"])} statuses, " <>
    "#{length(oracle["legacy"])} old pings, #{length(oracle["query"]["steps"])} queries, " <>
    "#{length(oracle["welcome"])} offers and #{length(oracle["conduct"])} codes of conduct are vanilla's"
)
