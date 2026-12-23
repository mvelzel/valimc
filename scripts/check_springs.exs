# Conduits and potent sulfur (VMC-045d, SpringsOracle): a conduit's frame, reach
# and hunt, what potent sulfur's gas passes for every state, the column a geyser
# throws things up in and its countdown, and whose eyes the gas reaches,
# against vanilla's block entities.
alias Valimc.Blocks.{Conduit, PotentSulfur}

[path] = System.argv()
data = path |> File.read!() |> :json.decode()

unless length(data["conduits"]) >= 240 and length(data["sulfur"]) >= 3000 and
         length(data["gas"]) >= 400,
       do: raise("Incomplete springs")

cells = fn rows -> Map.new(rows, fn [x, y, z, state] -> {{x, y, z}, state} end) end

same = fn got, want, what ->
  if got != want, do: raise("#{what}: #{inspect(got)}, vanilla #{inspect(want)}")
end

effect = fn {:add, id, [rung]} -> [id | Tuple.to_list(rung)] end
at = {8, 70, 8}

for {c, n} <- Enum.with_index(data["conduits"]) do
  blocks = cells.(c["blocks"])
  size = Conduit.frame(at, &Map.fetch!(blocks, &1))
  same.(size, c["size"], "Frame of conduit #{n}")
  active? = Conduit.active?(size)
  same.(active?, c["active"], "Conduit #{n} works")
  same.(Conduit.hunts?(size), c["hunting"], "Conduit #{n} hunts")
  names = if active?, do: ~w(activate ambient.short), else: []
  same.(Enum.map(names, &"minecraft:block.conduit.#{&1}"), c["sounds"], "Sounds of conduit #{n}")
  # Vanilla looks for a target only with a frame that hunts.
  box = if Conduit.hunts?(size), do: Tuple.to_list(Conduit.hunting_box(at)), else: nil
  same.(box, c["box"], "Hunt of conduit #{n}")

  for %{"at" => place} = p <- c["players"] do
    place = List.to_tuple(place)
    given = active? and p["wet"] and Conduit.reaches?(at, size, place)
    same.(if(given, do: [effect.(Conduit.power())], else: []), p["effects"], "Power of #{n}")
    same.(Conduit.holds?(at, place), p["near"], "Target of #{n} at #{inspect(place)}")
  end
end

for {digit, state} <- Enum.with_index(String.to_charlist(data["passes"])),
    do: same.(PotentSulfur.open?(state), digit == ?1, "Passing state #{state}")

for {c, n} <- Enum.with_index(data["sulfur"]) do
  [x, y, z] = c["at"]
  position = {x, y, z}
  depth = PotentSulfur.depth(c["column"])
  same.(depth || -1, c["depth"], "Water over sulfur #{n}")
  kind = String.to_existing_atom(c["kind"])

  if depth do
    seed = String.to_integer(c["seed"])
    after_ = PotentSulfur.countdown(kind, c["before"], position, depth, seed)
    same.(after_, c["after"], "Countdown of sulfur #{n}")
    next = if after_ == 0, do: Atom.to_string(PotentSulfur.next(kind))
    same.(next, c["next"], "Turn of sulfur #{n}")
    same.(if(next == "dormant", do: 1, else: 0), c["events"], "Events of sulfur #{n}")
    {box, limit} = PotentSulfur.column(position, c["column"], depth)
    same.(Tuple.to_list(box), c["box"], "Column of sulfur #{n}")
    same.(Tuple.to_list(PotentSulfur.cloud({x, y + 1 + depth, z})), c["cloud"], "Cloud of #{n}")

    for [vy, fall, thrown, fallen] <- c["thrown"] do
      same.(if(vy < limit, do: vy + PotentSulfur.force(), else: vy), thrown, "Throw of #{n}")
      same.(if(vy > -0.5, do: min(fall, 1.0), else: fall), fallen, "Fall over #{n}")
    end
  else
    same.(c["before"], c["after"], "Countdown of sulfur #{n}")
    same.(nil, c["box"], "Column of sulfur #{n}")
    same.(nil, c["cloud"], "Cloud of sulfur #{n}")
  end
end

reached =
  for {c, n} <- Enum.with_index(data["gas"]),
      blocks = cells.(c["blocks"]),
      [x, y, z, want] <- c["eyes"] do
    same.(
      PotentSulfur.reaches?(at, {x, y, z}, &Map.get(blocks, &1, 0)),
      want,
      "Gas #{n} at #{inspect({x, y, z})}"
    )

    want
  end

unless Enum.count(reached, & &1) > 1000, do: raise("The gas reached too few")

IO.puts(
  "PASS: #{length(data["conduits"])} conduits, #{length(data["sulfur"])} columns, " <>
    "#{byte_size(data["passes"])} states and #{length(reached)} eyes equal vanilla's."
)
