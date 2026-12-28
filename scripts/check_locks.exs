alias Valimc.Blocks.Lock
alias Valimc.Data.NBT
alias Valimc.Protocol.ItemData
alias Valimc.Text.{Reader, Snbt}

# Replays `LockOracle` (VMC-051f2): the locks vanilla reads, how it writes them
# and the stacks that open each.
[path] = System.argv()
facts = path |> File.read!() |> JSON.decode!()

unless facts["version"] == Valimc.Data.Version.minecraft() and
         facts["protocol"] == Valimc.Data.Version.protocol() and
         length(facts["locks"]) == 58 and length(facts["stacks"]) == 17,
       do: raise("Incomplete lock facts")

parse = fn text ->
  {tag, _} = Snbt.parse(Reader.new(text))
  tag
end

stacks =
  for text <- facts["stacks"] do
    if text do
      {:ok, stack} = ItemData.stack(parse.(text))
      stack
    end
  end

for row <- facts["locks"] do
  lock = Lock.read(parse.(row["lock"]))

  if lock not in [nil, {:compound, %{}}] != row["locked"],
    do: raise("#{row["lock"]}: read as #{inspect(lock)}, locked in vanilla: #{row["locked"]}")

  written = if row["written"], do: parse.(row["written"])

  if lock == nil != (written == nil) or (lock != nil and not NBT.same?(lock, written)),
    do: raise("#{row["lock"]}: written as #{inspect(lock)}, not #{row["written"]}")

  opens = Enum.map(stacks, &Lock.opens?(lock, :survival, &1))

  if opens != row["opens"] do
    wrong =
      for {ours, theirs, text} <- Enum.zip([opens, row["opens"], facts["stacks"]]),
          ours != theirs,
          do: {text, vanilla: theirs}

    raise("#{row["lock"]}: other keys: #{inspect(wrong)}")
  end

  true = Lock.opens?(lock, :spectator, nil)
end

IO.puts("PASS: #{length(facts["locks"])} locks against #{length(stacks)} stacks")
