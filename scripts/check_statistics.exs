# Replays StatisticsOracle on Valimc.Player.Statistics (VMC-052a): awards and
# resets with the statistics screen's packets, the files and the objectives'
# scores, how files are read, and what the use of each menu's block counts.
#
#   mix run --no-start scripts/check_statistics.exs STATISTICS.json
alias Valimc.Player.Statistics
alias Valimc.Protocol.Wire
alias Valimc.Protocol.Statistics, as: Names
alias Valimc.World.Scoreboard
alias Valimc.World.Scoreboard.Feed

defmodule Check do
  def same!(label, actual, expected) do
    unless actual == expected,
      do: raise("#{label} differs:\n  valimc  #{inspect(actual)}\n  vanilla #{inspect(expected)}")
  end

  def key("minecraft:" <> type, value), do: Names.named(type, value)

  # The packet's counts, over what the client knew.
  def client({_, body}, known), do: read(IO.iodata_to_binary(body), known)

  def read(bytes, known) do
    {:ok, count, rest} = Wire.read_varint(bytes)

    {known, <<>>} =
      Enum.reduce(1..count//1, {known, rest}, fn _, {known, rest} ->
        {:ok, type, rest} = Wire.read_varint(rest)
        {:ok, id, rest} = Wire.read_varint(rest)
        {:ok, value, rest} = Wire.read_varint(rest)
        {Map.put(known, {type, id}, value), rest}
      end)

    known
  end

  def flush(owner) do
    Feed.flush()
    _ = :sys.get_state(owner)
  end

  # A file's counts by name; its order is a hash map's.
  def file(text), do: JSON.decode!(text)
end

[path] = System.argv()
data = path |> File.read!() |> JSON.decode!()
player = %{uuid: <<1::128>>, name: "Alice"}
new = %{player: player, statistics: %{}}
award_stats = Valimc.Protocol.Data.id(:play, :clientbound, "award_stats")

for {type, id} <- data["types"] do
  "minecraft:" <> name = type
  value = if name == "custom", do: "minecraft:jump", else: nil

  value =
    value || if(name in ~w(killed killed_by), do: "minecraft:pig", else: "minecraft:stone")

  Check.same!("the id of #{type}", elem(Names.named(name, value), 0), id)
end

for {sequence, n} <- Enum.with_index(data["sequences"], 1) do
  {:ok, owner} = Scoreboard.start_link(dir: nil, broadcast: fn _ -> :ok end)

  for {criterion, i} <- Enum.with_index(sequence["objectives"]) do
    {:ok, _} = Scoreboard.run(:add_objective, ["o#{i}", criterion, "o"])
  end

  {state, _, _} =
    Enum.reduce(sequence["ops"], {new, %{}, %{}}, fn op, {state, ours, theirs} ->
      case op do
        ["send", hex] ->
          {packet, state} = Statistics.answer(state)
          {:ok, ^award_stats, body} = Wire.read_varint(Base.decode16!(hex, case: :lower))
          ours = Check.client(packet, ours)
          theirs = Check.read(body, theirs)
          # Vanilla sends an awarded count again though it did not change.
          Check.same!("sequence #{n}'s screen", ours, theirs)
          Check.flush(owner)
          {state, ours, theirs}

        ["rejoin"] ->
          text = Statistics.encode(state.statistics)
          {%{new | statistics: Statistics.decode(text)}, %{}, %{}}

        [kind, type, value | count] ->
          change = if kind == "award", do: {:add, hd(count)}, else: {:set, 0}
          state = Statistics.apply_changes(state, %{Check.key(type, value) => change})
          {state, ours, theirs}
      end
    end)

  Check.flush(owner)

  Check.same!(
    "sequence #{n}'s file",
    Check.file(Statistics.encode(state.statistics)),
    Check.file(sequence["file"])
  )

  Check.same!(
    "sequence #{n}'s scores",
    for(i <- 0..5, do: (score = Scoreboard.score("Alice", "o#{i}")) && score.value),
    sequence["scores"]
  )

  GenServer.stop(owner)
  :ets.delete(Scoreboard)
end

for %{"text" => text, "read" => read} <- data["files"],
    do:
      Check.same!(
        "the file #{text}",
        text |> Statistics.decode() |> Statistics.encode() |> Check.file(),
        Check.file(read)
      )

# Which statistic the use of a block counts, where ValiMC has its use.
opened =
  for [block, "minecraft:custom", "minecraft:" <> stat] <- data["opened"], do: {block, stat}

absent = ~w(eat_cake_slice interact_with_loom interact_with_cartography_table
            interact_with_stonecutter)

for {"minecraft:" <> block, stat} <- opened, stat not in absent do
  id = Valimc.Data.Blocks.id(block)
  # The bell and the note block count where the use rings or tunes them.
  unless stat in ~w(bell_ring tune_noteblock),
    do: Check.same!("the use of #{block}", Statistics.opened(id), String.to_existing_atom(stat))
end

counted = MapSet.new(opened, &elem(&1, 0))

for id <- 0..(Valimc.Data.Blocks.block_count() - 1),
    name = "minecraft:" <> Valimc.Data.Blocks.name(id),
    not MapSet.member?(counted, name),
    stat = Statistics.opened(id),
    do: raise("the use of #{name} counts #{stat}, in vanilla nothing")

IO.puts(
  "PASS: #{length(data["sequences"])} sequences, #{length(data["files"])} files and " <>
    "#{length(opened)} blocks count as vanilla's statistics."
)
