# Beacons (VMC-045b1, BeaconOracle): the effects each number of levels
# allows, and over random pyramids and columns the levels, the beam and the
# effects the players around it get, against vanilla's block entity.
alias Valimc.Blocks.Beacon
alias Valimc.Data.Box

[path] = System.argv()
data = path |> File.read!() |> :json.decode()
unless length(data["cases"]) >= 160, do: raise("Incomplete beacons")

effect = fn id -> if id >= 0, do: id end
choices = [-1 | Enum.to_list(0..(data["effects"] - 1))]
valid = MapSet.new(data["valid"])

for levels <- 0..4, first <- choices, second <- choices do
  got = Beacon.valid?(effect.(first), effect.(second), levels)
  want = MapSet.member?(valid, [levels, first, second])
  if got != want, do: raise("Levels #{levels}, #{first} and #{second}: #{got}, vanilla #{want}")
end

for c <- data["cases"] do
  [x, y, z] = c["at"]
  base = Map.new(c["base"], fn [x, y, z, state] -> {{x, y, z}, state} end)
  lit = Beacon.clear?(c["column"])
  if lit != c["lit"], do: raise("#{inspect(c["column"])}: lit #{lit}")
  levels = if lit, do: Beacon.levels({x, y, z}, -64, &Map.fetch!(base, &1)), else: 0
  if levels != c["levels"], do: raise("#{levels} levels, vanilla #{c["levels"]}")

  # Vanilla walks the beam ten blocks a tick and tells of a change of levels
  # only when a walk ends in the tick that finds it: always under a low sky.
  # ValiMC always tells.
  low = length(c["column"]) < 8
  names = [ambient: levels > 0, activate: levels > 0 and low]
  sounds = for {name, true} <- names, do: "minecraft:block.beacon.#{name}"
  heard = if low, do: c["sounds"], else: Enum.take(c["sounds"], 1)
  if sounds != heard, do: raise("Sounds #{inspect(sounds)}, vanilla #{inspect(c["sounds"])}")

  if c["seen"] && List.to_tuple(c["seen"]) != Beacon.seen_box({x, y, z}),
    do: raise("Seen #{inspect(c["seen"])}")

  view = %{levels: levels, primary: effect.(c["primary"]), secondary: effect.(c["secondary"])}
  given = for {id, rung} <- Beacon.effects(view), do: [id | Tuple.to_list(rung)]

  for %{"box" => box, "effects" => want} <- c["players"] do
    near = Box.intersects?(Beacon.reach({x, y, z}, levels, 384), List.to_tuple(box))
    got = if near, do: given, else: []

    if got != want,
      do: raise("#{inspect(view)} at #{inspect(box)}: #{inspect(got)}, vanilla #{inspect(want)}")
  end
end

IO.puts(
  "PASS: #{length(data["cases"])} beacons and #{MapSet.size(valid)} choices of effects equal vanilla's."
)
