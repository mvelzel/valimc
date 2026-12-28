# VMC-032c6a: decorated pot and jukebox uses and song timing against
# `PotJukeboxOracle cases`: the outcome, the stacks after, the wobble,
# sounds, particles and level events, an ejected disc's position, and each
# song's notes, stop and comparator output.
alias Valimc.Blocks.{DecoratedPot, Jukebox}
alias Valimc.Data.Float32
alias Valimc.Protocol.ItemStack

[path] = System.argv()
raw = JSON.decode!(File.read!(path))
true = raw["version"] == Valimc.Data.Version.minecraft()

stack = fn
  nil ->
    nil

  ["minecraft:" <> name, count, cost] ->
    stack = ItemStack.new(name, count)
    if cost == 0, do: stack, else: %{stack | components: %{"minecraft:repair_cost" => cost}}
end

left = fn
  nil, _creative -> nil
  held, true -> held
  %{count: 1}, false -> nil
  held, false -> %{held | count: held.count - 1}
end

hand = fn
  "main" -> :main
  "off" -> :off
end

fail = fn kind, row, got -> raise "#{kind} mismatch: #{inspect(row)}\ngot #{inspect(got)}" end

for row <- raw["pots"] do
  inside = stack.(row["inside"])
  held = stack.(row["held"])

  got =
    case DecoratedPot.use(inside, held, hand.(row["hand"])) do
      {:insert, next, pitch} ->
        {"item:success", next, left.(held, row["creative"]),
         [
           ["block_event", 1, DecoratedPot.wobble(:insert)],
           ["sound", "minecraft:block.decorated_pot.insert", 1.0, pitch],
           ["particles", "minecraft:dust_plume", 0.5, 1.2, 0.5, 7, 0.0, 0.0, 0.0, 0.0]
         ]}

      :fail ->
        {"without_item:success", inside, held,
         [
           ["sound", "minecraft:block.decorated_pot.insert_fail", 1.0, 1.0],
           ["block_event", 1, DecoratedPot.wobble(:fail)]
         ]}

      :pass ->
        {"item:try_empty", inside, held, []}
    end

  # The particles' y is the block's plus 1.2 in doubles.
  events =
    Enum.map(row["events"], fn
      ["particles", type, x, y, z | rest] -> ["particles", type, x, Float.round(y, 9), z | rest]
      ["sound", name, volume, pitch] -> ["sound", name, volume, Float32.round(pitch)]
      event -> event
    end)

  expected = {row["result"], stack.(row["inside_after"]), stack.(row["held_after"]), events}
  if got != expected, do: fail.("pot", row, got)
end

for row <- raw["jukeboxes"] do
  state = Jukebox.with_record(row["has_record"])
  inside = stack.(row["inside"])
  held = stack.(row["held"])

  got =
    case Jukebox.use(state, held, hand.(row["hand"])) do
      {:insert, disc} ->
        {_song, events} = Jukebox.set_disc(nil, disc)

        {"item:success", disc, left.(held, row["creative"]), Jukebox.with_record(true),
         for({type, data} <- events, do: ["level_event", type, data])}

      :eject ->
        # The oracle's disc plays (`setSongItemWithoutPlaying`): taking it stops it.
        {_song, events} = Jukebox.set_disc({Jukebox.song(inside), 0}, nil)
        [dx, dz] = row["draws"]
        {x, y, z} = Jukebox.eject_at({0, 0, 0}, {dx, dz})

        {"without_item:success", nil, held, Jukebox.with_record(false),
         for({type, data} <- events, do: ["level_event", type, data]) ++
           [["drop", x, y, z, row["inside"]]]}

      :pass ->
        result = if hand.(row["hand"]) == :main, do: "without_item:pass", else: "item:try_empty"
        {result, inside, held, state, []}
    end

  events =
    Enum.map(row["events"], fn
      ["drop", x, y, z, item] ->
        ["drop", Float.round(x, 9), Float.round(y, 9), Float.round(z, 9), item]

      event ->
        event
    end)

  got =
    case got do
      {r, i, h, s, [_ | _] = e} ->
        {r, i, h, s,
         Enum.map(e, fn
           ["drop", x, y, z, item] ->
             ["drop", Float.round(x, 9), Float.round(y, 9), Float.round(z, 9), item]

           event ->
             event
         end)}

      other ->
        other
    end

  expected =
    {row["result"], stack.(row["inside_after"]), stack.(row["held_after"]), row["state_after"],
     events}

  if got != expected, do: fail.("jukebox", row, got)
end

for row <- raw["plays"] do
  disc = stack.([row["item"], 1, 0])
  {song, events} = Jukebox.set_disc(nil, disc)

  unless row["insert"] ==
           [["set", Jukebox.with_record(true)]] ++
             for({t, d} <- events, do: ["level_event", t, d]),
         do: fail.("song start", row, events)

  {notes, stopped} =
    Stream.iterate(0, &(&1 + 1))
    |> Enum.reduce_while({song, [], nil}, fn tick, {song, notes, _} ->
      {next, effects} = Jukebox.tick(song)
      notes = if :note in effects, do: [tick | notes], else: notes

      if Enum.any?(effects, &match?({:level_event, 1011, 0}, &1)),
        do: {:halt, {Enum.reverse(notes), tick}},
        else: {:cont, {next, notes, nil}}
    end)

  unless notes == row["notes"] and stopped == row["stopped"] and
           Jukebox.comparator(disc) == row["comparator"] and
           Enum.map(row["colors"], &Jukebox.note_color/1) |> length() == length(notes),
         do: fail.("song", Map.delete(row, "notes"), {length(notes), stopped})
end

IO.puts(
  "PASS: #{length(raw["pots"])} decorated pot uses, #{length(raw["jukeboxes"])} jukebox uses " <>
    "and #{length(raw["plays"])} songs played to their end"
)
