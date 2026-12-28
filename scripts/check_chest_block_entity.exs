alias Valimc.Blocks.ChestBlockEntity
alias Valimc.Protocol.Data
alias Valimc.World.Chunk
[input, output] = System.argv()
raw = JSON.decode!(File.read!(input))

true =
  raw["version"] == Valimc.Data.Version.minecraft() and
    raw["protocol"] == Valimc.Data.Version.protocol() and raw["block_entity_type"] == 1

for row <- raw["cases"] do
  position = List.to_tuple(row["position"])
  bytes = ChestBlockEntity.chunk_entry(position) |> IO.iodata_to_binary()
  true = Base.encode16(bytes, case: :lower) == row["chunk_hex"]
  {id, payload} = ChestBlockEntity.update(position)
  true = id == Data.id(:play, :clientbound, "block_entity_data")
  true = Base.encode16(IO.iodata_to_binary(payload), case: :lower) == row["update_hex"]
end

block = Valimc.Data.Blocks.default_state("chest")
# A chunk of copper chests (VMC-032c4) lists them as chests too, so a client
# that reconnects renders them.
coppers =
  for state <- Enum.sort(Valimc.Blocks.Chest.single_states()),
      Valimc.Blocks.Chest.states()[state]["block"] != "chest",
      do: state

copper_positions =
  for {state, i} <- Enum.with_index(coppers), do: {{32 + rem(i, 16), 70 + div(i, 16), 48}, state}

fixtures = [
  {{0, 0}, Enum.map([{1, 64, 2}, {14, 65, 15}], &{&1, block})},
  {{-1, -2}, Enum.map([{-1, 63, -17}, {-16, 319, -32}], &{&1, block})},
  {{2, 3}, copper_positions}
]

Chunk.load!()

chunks =
  for {key, cells} <- fixtures do
    positions = Enum.map(cells, &elem(&1, 0))
    edits = Map.new(cells)
    {_, payload} = Chunk.encode(key, edits)

    %{
      x: elem(key, 0),
      z: elem(key, 1),
      positions: Enum.map(positions, &Tuple.to_list/1),
      trapped:
        for({at, state} <- cells, Valimc.Blocks.Chest.trapped?(state), do: Tuple.to_list(at)),
      wire: Base.encode16(IO.iodata_to_binary(payload), case: :lower)
    }
  end

File.write!(output, JSON.encode!(chunks))

IO.puts(
  "PASS: 64 exact native chest chunk-entry/update bodies and three complete chunk fixtures (#{length(coppers)} copper chests); Mojang decode and GUI rendering follow."
)
